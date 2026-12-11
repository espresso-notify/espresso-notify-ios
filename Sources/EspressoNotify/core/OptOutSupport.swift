// Opt-out & Erasure (GDPR Art.17 / LGPD Art.18-VI).
//
// Public facade methods on the `EspressoNotify` enum:
//   - EspressoNotify.disableSDK()      — blocks all data collection/sending
//   - EspressoNotify.enableSDK()       — turns the SDK back on after disableSDK()
//   - EspressoNotify.wipeLocalData()   — clears the user data on the phone at once, then makes ONE attempt to
//                                        erase the device on the server
//   - EspressoNotify.forgetDevice()    — calls DELETE /v1/devices then wipes (THROWS on non-2xx)
//
// Internal helpers (used by tests and the facade):
//   - WipeHelper       — static helpers for file and UserDefaults cleanup
//   - ForgetDeviceHelper — static helper that posts the erasure request then wipes
//
// ROUTES:
//   - DELETE /v1/devices — GDPR erasure; THROW on any non-2xx.
//   - Payload: { "push_token": "<token>", "device_id": "<device_id>" } (the erase of wipeLocalData names the device_id only)
//     At least one of push_token / device_id required.
//
// SECURITY:
//   - signing_secret is NEVER logged.
//   - Keychain wipe is synchronous (SecItemDelete is synchronous) — no window for process-death loss.
//   - Queue file deletion is best-effort; failure is NOT fatal (already erased server-side).

import Foundation

// MARK: - WipeHelper (internal — used by tests and Espresso facade)

/// Internal namespace for local data wipe operations.
///
/// Separated from the `Espresso` facade to keep testability high — tests can call
/// `WipeHelper` directly without needing the full `EspressoRuntime` to be initialised.
enum WipeHelper {

    /// Delete the offline queue file from `container`.
    ///
    /// The offline queue is stored as `espresso_queue.json` in `container`
    /// (Application Support or App Group container when `appGroupId` is set).
    /// Deletion is best-effort — if the file does not exist, this is a no-op.
    ///
    /// - Parameter container: The directory URL passed to `EspressoStore.init(container:)`.
    static func deleteOfflineQueue(at container: URL) {
        let queueFile = container.appendingPathComponent("espresso_queue.json")
        try? FileManager.default.removeItem(at: queueFile)
        // The extension's queue file holds push tokens too.
        let extensionQueue = container.appendingPathComponent(NSEQueue.fileName)
        try? FileManager.default.removeItem(at: extensionQueue)
    }

    /// Clear all non-secret App Group UserDefaults keys written by the SDK.
    ///
    /// Keys cleared:
    ///   - `espresso.projectId`   — public project identifier
    ///   - `espresso.baseURL`     — backend URL
    ///   - `espresso.pins`        — TLS pinning hashes (non-secret)
    ///   - `espresso.pinnedHost`  — pinned host (non-secret)
    ///
    /// Clearing these is appropriate on wipe so a fresh `initialize()` starts clean.
    /// `nil` groupId is a no-op (no App Group was configured).
    ///
    /// - Parameter groupId: The `appGroupId` from `EspressoConfig`, or `nil` if not set.
    static func clearAppGroupDefaults(groupId: String?) {
        guard let groupId, let defaults = UserDefaults(suiteName: groupId) else { return }
        defaults.removeObject(forKey: "espresso.projectId")
        defaults.removeObject(forKey: "espresso.baseURL")
        defaults.removeObject(forKey: "espresso.pins")
        defaults.removeObject(forKey: "espresso.pinnedHost")
        defaults.removeObject(forKey: "espresso.requirePinning")
        // The copy of the consent the extension reads goes with the Keychain value it mirrors.
        defaults.removeObject(forKey: KeychainStore.Flags.consentGiven)
    }

    /// Perform a full local wipe: Keychain keys + App Group UserDefaults + offline queue file.
    ///
    /// - Parameters:
    ///   - keychainStore: The SDK's Keychain store instance.
    ///   - container:     The container directory holding `espresso_queue.json`.
    ///   - appGroupId:    Optional App Group identifier for UserDefaults cleanup.
    ///   - keepingDevice: `true` keeps the stored device id and push token (`wipeLocalData` until the server confirms
    ///                    the erase of the device; the signing key is never a Keychain item of the store).
    static func wipeAll(
        keychainStore: KeychainStore,
        container: URL,
        appGroupId: String?,
        keepingDevice: Bool = false
    ) {
        // 1. Clear the Keychain keys (synchronous SecItemDelete calls).
        keychainStore.deleteAll(keepingDevice: keepingDevice)
        // 2. Clear UserDefaults App Group keys (non-secret pinning config).
        clearAppGroupDefaults(groupId: appGroupId)
        // 3. Delete the offline queue file.
        deleteOfflineQueue(at: container)
    }
}

// MARK: - ForgetDeviceHelper (internal — used by tests and Espresso facade)

/// Internal helper that sends the GDPR erasure request and, on success, wipes local data.
///
/// Called by `EspressoNotify.forgetDevice()`.
/// Separated from the facade so tests can call it without a full SDK runtime.
enum ForgetDeviceHelper {

    /// Send DELETE /v1/devices and wipe all local data on success.
    ///
    /// THROWS on any non-2xx (erasure failure must surface).
    /// On non-2xx, local data is NOT wiped (the server still holds the device record).
    ///
    /// - Parameters:
    ///   - transport:    The HTTP transport.
    ///   - store:        The SDK's actor-based store (reads lastToken, deviceId).
    ///   - keychainStore: The Keychain store to wipe on success.
    ///   - container:    The offline queue container directory.
    ///   - appGroupId:   Optional App Group identifier for UserDefaults cleanup.
    ///   - identityToken: The signed identity token for projects that verify it; when `nil`
    ///                   the token the SDK kept with the identified user is used.
    ///   - externalId:   The user the token is for; when `nil` the identified user. Pass it to renew
    ///                   the token after an app restart that left no identified user.
    ///   - renewal:      Renews an expired token once; the running SDK passes the shared one.
    ///   - afterConfirmed: Runs once the erase answered 204 or 404 and the local data went: the running SDK drops the
    ///                   signing key, the device id and the stored token and starts a new device.
    static func performForget(
        transport: any EspressoTransporting,
        store: EspressoStore,
        keychainStore: KeychainStore,
        container: URL,
        appGroupId: String? = nil,
        identityToken: String? = nil,
        externalId: String? = nil,
        renewal: IdentityTokenRenewal? = nil,
        afterConfirmed: (@Sendable () async -> Void)? = nil
    ) async throws {
        // Read push_token and device_id from the actor.
        let pushToken = await store.lastToken
        let deviceId  = await store.deviceId
        let storedUser = await store.externalId
        let user      = externalId ?? storedUser
        let renewal   = renewal ?? .make(provider: nil, store: store, keychainStore: keychainStore)

        // Build the erasure payload.
        // At least one of push_token / device_id must be non-empty.
        var payload: [String: Any] = [:]
        if let token = pushToken, !token.isEmpty {
            payload["push_token"] = token
        }
        if let did = deviceId, !did.isEmpty {
            payload["device_id"] = did
        }

        // Guard: we must have at least one identifier (the server answers 400 otherwise).
        guard !payload.isEmpty else {
            throw EspressoNotifyError.http(status: 400, code: nil, retryAfter: nil, path: "/v1/devices")
        }

        // THROW on non-2xx (forgetDevice), except a 404: the server no longer
        // knows the device, so there is nothing left to erase there and the local data must go.
        // A 401 `identity_token_expired` is renewed once and sent again.
        nonisolated(unsafe) let baseBody = payload   // never changed after this line
        do {
            _ = try await renewal.run(externalId: user, token: identityToken) { token in
                var sent = baseBody
                if let token { sent["identity_token"] = token }
                let request = EspressoRequest(
                    method: "DELETE", path: "/v1/devices", body: try JSONSerialization.data(withJSONObject: sent))
                return try await transport.send(request, op: "forgetDevice")
            }
        } catch EspressoNotifyError.http(status: 404, _, _, _) {
            EspressoLog.info("forgetDevice: the server does not know the device; clearing local data")
        }

        // Only wipe local data when the server confirmed erasure (2xx) or no longer has the device.
        WipeHelper.wipeAll(
            keychainStore: keychainStore,
            container: container,
            appGroupId: appGroupId
        )
        // And what the running SDK holds in memory: the queue, the token, the user, the identity tokens.
        await store.eraseAll()
        await renewal.clear()
        // The erase deleted the key the server held for the id, so the key and the id go too.
        await afterConfirmed?()
    }
}

// MARK: - DeviceEraseGate

/// The erase attempt of `wipeLocalData` that is under way. `register` waits for it, so a register called right
/// after the wipe goes out under the id and the key the answer leaves. Attempts run one after the other.
final class DeviceEraseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Task<Void, Never>?

    /// Queue `operation` behind the one before it. Returns at once; `settled()` waits for it.
    func run(_ operation: @escaping @Sendable () async -> Void) {
        lock.lock()
        defer { lock.unlock() }
        let previous = last
        last = Task {
            await previous?.value
            await operation()
        }
    }

    /// Returns when every attempt queued so far has an answer (at once when none is under way).
    func settled() async {
        let current = lock.withLock { last }
        await current?.value
    }
}

// MARK: - DeviceErase (the one attempt of wipeLocalData)

/// The single `DELETE /v1/devices` that `wipeLocalData` makes.
enum DeviceErase {

    /// The one warning of an erase the server did not confirm. A fixed code: no value is ever in it.
    static let notConfirmedWarning = "device_erase_not_confirmed: wipeLocalData cleared the phone, but the server did not confirm the erase of the device, so it keeps its id. Remove it with your secret key or in the dashboard."

    /// Name of the notification the SDK posts once the server confirmed the erase of the device. The
    /// Firebase bridge listens for it and deletes the FCM token; the core never imports Firebase.
    static let confirmedNotification = Notification.Name("com.espressonotify.sdk.deviceErased")

    /// 204 confirms it, and so does 404 `not_found` (nothing left to erase). Anything else does not: another
    /// status, a timeout, no network, a request that could not be signed.
    static func isConfirmed(_ error: Error?) -> Bool {
        guard let error else { return true }
        if case EspressoNotifyError.http(let status, let code, _, _) = error { return status == 404 && code == "not_found" }
        return false
    }

    /// Send the erase once: the device id only in the body (never `push_token`: a row the device registered under
    /// an earlier token is reached too), the identity token when one is held. The transport signs it with the
    /// current key. Returns whether the server confirmed it; nothing is retried and nothing is stored.
    static func send(transport: any EspressoTransporting, deviceId: String, identityToken: String?) async -> Bool {
        var payload: [String: Any] = ["device_id": deviceId]
        if let identityToken, !identityToken.isEmpty { payload["identity_token"] = identityToken }
        do {
            let body = try JSONSerialization.data(withJSONObject: payload)
            try await transport.send(EspressoRequest(method: "DELETE", path: "/v1/devices", body: body), op: "wipeLocalData")
            return isConfirmed(nil)
        } catch {
            return isConfirmed(error)
        }
    }
}

// MARK: - LocalWipe

/// `wipeLocalData` and the local half of `forgetDevice` over the parts of a running SDK.
struct LocalWipe: Sendable {
    let transport: any EspressoTransporting
    let store: EspressoStore
    let keychainStore: KeychainStore
    let container: URL
    let appGroupId: String?
    let identityTokens: IdentityTokenRenewal
    let devices: EspressoNotifyDevices
    let signer: SecureEnclaveRequestSigner?

    init(runtime r: EspressoRuntime) {
        self.init(transport: r.transport, store: r.store, keychainStore: r.keychainStore,
                  container: r.store.fileURL.deletingLastPathComponent(), appGroupId: r.config.appGroupId,
                  identityTokens: r.identityTokens, devices: r.devices, signer: r.signer)
    }

    init(transport: any EspressoTransporting, store: EspressoStore, keychainStore: KeychainStore, container: URL,
         appGroupId: String?, identityTokens: IdentityTokenRenewal, devices: EspressoNotifyDevices,
         signer: SecureEnclaveRequestSigner?) {
        self.transport = transport
        self.store = store
        self.keychainStore = keychainStore
        self.container = container
        self.appGroupId = appGroupId
        self.identityTokens = identityTokens
        self.devices = devices
        self.signer = signer
    }

    /// `EspressoNotify.wipeLocalData()`: the user data goes at once and the erase of the device is tried once.
    ///
    /// Synchronous part: read what the Keychain is about to lose, then clear the Keychain items (the device id
    /// and the push token stay), the App Group defaults and the queue files. The rest runs on the SDK's task, in
    /// order: read the identity token the SDK holds for the old user, forget what the running SDK holds, make the
    /// one erase attempt. A register waits for the answer.
    func run() {
        let storedUser = keychainStore.string(forKey: KeychainStore.Keys.identity)
        let storedToken = keychainStore.string(forKey: KeychainStore.Keys.identityToken)
        let deviceId = devices.currentDeviceId
        WipeHelper.wipeAll(keychainStore: keychainStore, container: container, appGroupId: appGroupId,
                           keepingDevice: true)
        devices.eraseGate.run {
            // The identity token lives in memory for this call only: it is read before anything is forgotten and is
            // never written to the Keychain, the queue or a log.
            let user = await store.externalId ?? storedUser
            var identityToken: String?
            if let user {
                identityToken = await identityTokens.token(for: user)
                if identityToken == nil { identityToken = await store.identityToken(for: user) }
                if identityToken == nil, user == storedUser { identityToken = storedToken }
            }
            await store.eraseAll(keepingToken: true)
            await identityTokens.clear()
            devices.languageChoice.reset()
            guard !deviceId.isEmpty else { return }
            if await DeviceErase.send(transport: transport, deviceId: deviceId, identityToken: identityToken) {
                await dropDevice()
            } else {
                EspressoLog.warn(DeviceErase.notConfirmedWarning)
            }
        }
    }

    /// The confirmed branch, shared by a confirmed `wipeLocalData` and a `forgetDevice` whose erase
    /// answered 204 or 404: the server deleted the key it held for the id, so the signing key, the device id and
    /// the stored push token go (the FCM token too, through the bridge) and the next register starts a new device.
    func dropDevice() async {
        keychainStore.delete(forKey: KeychainStore.Keys.deviceId)
        keychainStore.delete(forKey: KeychainStore.Keys.pushToken)
        await store.setLastToken(nil)
        // The erase reached every row of the device: no token of it is linked to a user any more.
        devices.unlinkMark.clear()
        // IDFV is stable per vendor and would give the same id back: a new device needs a fresh one.
        let fresh = UUID().uuidString
        signer?.startNewDevice(id: fresh)
        devices.startNewDevice(id: fresh)
        await store.setDeviceId(fresh)
        // While consent is missing the SDK stores nothing but its flag; `ConsentCoordinator` writes the id then.
        if !(await store.needsConsentGate) { keychainStore.set(fresh, forKey: KeychainStore.Keys.deviceId) }
        NotificationCenter.default.post(name: DeviceErase.confirmedNotification, object: nil)
    }
}

// MARK: - Espresso opt-out facade

extension EspressoNotify {

    // MARK: disableSDK

    /// Block all data collection and sending (opt-out / GDPR / LGPD).
    ///
    /// Sets the SDK's `consentGiven` to `false` and marks the store
    /// as disabled so that subsequent `trackEvent` / `enqueue` calls are dropped silently.
    ///
    /// Token rotation (`TokenRefreshObserver` / `APNsProvider`) is NOT blocked — device
    /// token maintenance is infrastructure, not PII.
    ///
    /// To turn the SDK back on call `EspressoNotify.enableSDK()`. With `requireConsent` the app
    /// also calls `EspressoNotify.setConsentGiven(true)`: disabling revokes consent.
    ///
    /// The opt-out survives a relaunch: the SDK stays disabled until `enableSDK()`, sends nothing
    /// (not even what an earlier launch left in the queue), registers no push token and the service
    /// extension reports no `received`. The data already on the device stays; `forgetDevice()` or
    /// `wipeLocalData()` erase it.
    ///
    /// SILENT — never throws.
    public static func disableSDK() async {
        guard let r = runtime else { return }
        // Revoke consent (buffers future track ops, or makes them no-ops when combined with disabled flag).
        await r.store.setConsentGiven(false, keychainStore: r.keychainStore)
        // Disable the store so enqueue() is a no-op regardless of consent state.
        await r.store.setSDKDisabled(true)
    }

    // MARK: enableSDK

    /// Turn the SDK back on after `EspressoNotify.disableSDK()`.
    ///
    /// Events are queued and sent again from now on. Consent is not given again: with
    /// `EspressoConfig.requireConsent` the app still calls `EspressoNotify.setConsentGiven(true)`.
    /// Safe to call when the SDK is not disabled and before `initialize(_:)` succeeded.
    ///
    /// SILENT — never throws.
    public static func enableSDK() async {
        guard let r = runtime else { return }
        await r.consent.enableSDK()
    }

    // MARK: wipeLocalData

    /// Clear what the SDK stored for the user on the phone at once, then erase the device on the server in one request.
    ///
    /// Clears at once:
    /// - The Keychain items of the user: `signingSecret`, `consentGiven`, `projectId`, `identity`, the identity
    ///   token and the queue key. The stored device id and push token stay, with the signing key (see below).
    /// - UserDefaults App Group keys: `espresso.pins`, `espresso.pinnedHost`,
    ///   `espresso.projectId`, `espresso.baseURL`.
    /// - The offline queues in Application Support / the App Group container.
    ///
    /// Then it makes ONE attempt to erase the device on the server: `DELETE /v1/devices` with the old device id only,
    /// signed with the current key when signing is on, and with the identity token the SDK held for the old user
    /// (read before the wipe, kept in memory for this call and never stored). It never sends the erase a second time:
    /// not at the next `initialize`, not before a register.
    ///
    /// - When the server answers 204, or 404 `not_found`, the SDK drops the signing key, the device id and the stored
    ///   push token (with `EspressoNotifyFCM` it deletes the FCM token too), and the next register starts a new device.
    /// - Any other answer, a timeout or no network leaves the device id, the signing key and the push token as they
    ///   are and logs one warning: the device is still on the server. Remove it from your backend with the secret key
    ///   (`DELETE /v1/devices`) or in the dashboard.
    ///
    /// The call returns at once and never throws; the erase runs on the SDK's task, so a register called right after
    /// it goes out after the answer. The opt-out of `disableSDK()` is kept. For an erase that must fail loudly, call
    /// `EspressoNotify.forgetDevice()`.
    ///
    /// SILENT — never throws.
    public static func wipeLocalData() {
        guard let r = runtime else { return }
        LocalWipe(runtime: r).run()
    }

    // MARK: forgetDevice

    /// GDPR Art.17 / LGPD Art.18-VI right-to-erasure. The one erase call of the SDK.
    ///
    /// Calls `DELETE /v1/devices` with the current `push_token` + `device_id`,
    /// which hard-deletes the push token row and cascades to `notification_events` and
    /// `lifecycle_events` server-side. On success it clears all locally cached SDK state, and drops the
    /// signing key, the device id and the stored push token: the server deleted the key it held for the id,
    /// so the next register starts a new device. It sends no second erase.
    ///
    /// - THROWS on any non-2xx response (erasure failures must surface),
    ///   except a 404: the server no longer knows the device, so the local data is cleared.
    ///   When the request fails otherwise, local data is NOT wiped (the server still holds the record).
    ///
    /// Call when the user invokes a "forget me" / GDPR deletion flow. After a successful call no
    /// identity, token or queued event is left on the device and the device is not registered. The
    /// SDK stays initialized: the next push token the system delivers (it comes again at the next
    /// launch, or after `requestPermission()`) registers a new device.
    ///
    /// - Parameters:
    ///   - identityToken: The signed token that proves the user of this device, minted by your
    ///     server, for projects that verify identity. When omitted, the token kept with the
    ///     identified user is used; when the server says it expired, the SDK asks
    ///     `EspressoConfig.identityTokenProvider` for a new one, once.
    ///   - externalId: The user to ask the provider for. When omitted, the identified user. Pass it
    ///     when the app restarted and the SDK has no identified user to renew the token for.
    /// - Throws: `EspressoNotifyError.http` on non-2xx, `EspressoNotifyError.transport` on network failure.
    public static func forgetDevice(identityToken: String? = nil, externalId: String? = nil) async throws {
        let r = try requireRuntime()
        try await ForgetDeviceHelper.performForget(
            transport: r.transport,
            store: r.store,
            keychainStore: r.keychainStore,
            container: r.store.fileURL.deletingLastPathComponent(),
            appGroupId: r.config.appGroupId,
            identityToken: identityToken,
            externalId: externalId,
            renewal: r.identityTokens,
            afterConfirmed: { await LocalWipe(runtime: r).dropDevice() }
        )
        // The Keychain copy of the language went with the rest; the running SDK forgets it too.
        r.devices.languageChoice.reset()
    }
}
