// EspressoNotifyDevices facade: register/identify/unregister/updateMetadata → /v1/devices/*
//
// ROUTES:
//   POST /v1/devices/register   — no attestation gate (bootstrap)
//   POST /v1/devices/identify   — attestation gate
//   POST /v1/devices/unregister — attestation gate; anonymizes only, never deletes the row
//   PUT  /v1/devices/metadata   — attestation gate
//
// JSON TAG QUIRK (critical — back-end controller field-level):
//   register/identify/unregister → "pushToken" (camelCase)
//   metadata PUT → "push_token" (snake_case)
//   All other fields: snake_case throughout.
//
// MUTATIONS: register/identify/unregister/updateMetadata all THROW on any failure
// (they never enqueue in the silent queue).
//
// IDENTITY STATE MACHINE:
//   ANONYMOUS ──identify──► IDENTIFIED
//   IDENTIFIED ──unregister──► ANONYMOUS
//   IDENTIFIED ──identify(sameId)──► IDENTIFIED (self-transition)
//   IDENTIFIED(a) ──identify(b), register(user: b)──► IDENTIFIED(b), or ANONYMOUS when it fails (below)
//
// SWITCH OF USER: any call that links a user while another one is linked.
// It is one request when it succeeds, and it fails closed (`switchUser`).
//
// PROVIDER:
//   provider:"apns" is REQUIRED for APNs delivery (omitting → backend defaults to "expo",
//   token is never delivered by the native APNs sender).
//   provider:"fcm" is used for iOS+Firebase path.
//   provider is sent ONLY when known (not as empty string — back-compat for older backends).
//
// Auth: Authorization: Bearer <projectId> — set by EspressoTransport.

import Foundation

// MARK: - EspressoNotifyUserTraits

/// User trait payload for register and identify calls.
public struct EspressoNotifyUserTraits: Sendable {
    /// Your identifier of the user. Sent as `external_id`; required to link a user at registration.
    public let externalId: String?
    /// The user's display name, optional. Sent as `name`.
    public let name: String?
    /// The proof that `externalId` belongs to whoever is calling: a signed token (a JWT, ES256) that
    /// your server mints with the project's private key, with the external id as its subject. Sent
    /// as `identity_token` on `register`. A project that verifies identity refuses a register that
    /// links a user without it. When it has expired the SDK asks
    /// `EspressoConfig.identityTokenProvider` for a new one, once.
    public let identityToken: String?

    /// Creates user traits; every field is optional.
    public init(externalId: String? = nil, name: String? = nil, identityToken: String? = nil) {
        self.externalId    = externalId
        self.name          = name
        self.identityToken = identityToken
    }
}

// MARK: - RegisterResponse

/// Decoded response from POST /v1/devices/register.
/// Backend returns: {"success": true, "id": <uint>, "user_id": <uint> [, "signing_secret": "<hex>"]}
/// `signing_secret` is conditionally present when signing_key_type == "hmac".
struct RegisterResponse: Decodable {
    let success: Bool
    let id: UInt
    let userId: UInt
    /// HMAC key (hex string) — returned ONCE at registration; persist immediately.
    /// Only present when signing_key_type == "hmac" was sent in the register request.
    let signingSecret: String?

    enum CodingKeys: String, CodingKey {
        case success
        case id
        case userId = "user_id"
        case signingSecret = "signing_secret"
    }
}

// MARK: - EspressoTransportingWithBody

/// Extension on EspressoTransporting that supports returning a decodable body alongside the status.
/// The base protocol returns only a status code; EspressoNotifyDevices needs the JSON response body from register.
/// This internal protocol extends the transport contract without breaking existing conformances.
///
/// Note: In the real EspressoTransport, `send` already has access to the body via URLSession.
/// We extend the transport with `sendDecodable` so EspressoNotifyDevices can decode register responses
/// without coupling to URLSession internals. This is the minimal seam needed; a fuller
/// refactor can be done when signing or other features need response body access.
/// Made public so CategoryRegistrar can use it as a public seam.
protocol EspressoTransportingWithBody: EspressoTransporting {
    func sendDecodable<T: Decodable>(_ request: EspressoRequest, op: String) async throws -> T
}

// MARK: - EspressoTransport + sendDecodable

/// Default implementation of `sendDecodable` for `EspressoTransport`.
/// Sends the request, gets the URLResponse+Data, and decodes the body if 2xx.
extension EspressoTransport: EspressoTransportingWithBody {
    func sendDecodable<T: Decodable>(_ request: EspressoRequest, op: String) async throws -> T {
        try requirePinningIfAsked()
        var urlRequest = makeURLRequest(request)
        // Inject X-KM-* signing headers when a signer is configured.
        try requestSigner?(&urlRequest, request)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch {
            throw EspressoNotifyError.transport(error)
        }
        let httpResponse = response as! HTTPURLResponse
        let status = httpResponse.statusCode
        guard (200..<300).contains(status) else {
            throw Self.httpError(response: httpResponse, body: data, path: request.path)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - EspressoNotifyDevices

/// Device-management facade exposed via `EspressoNotify.devices`.
///
/// All four methods THROW on failure — they are identity/device mutations, not best-effort events.
/// They never enqueue in the silent offline queue (EspressoStore.enqueue is for track*/lifecycle).
///
/// Structured to accept dependencies directly for testability.
/// `EspressoRuntime` builds the single live instance that `EspressoNotify.devices` returns.
public final class EspressoNotifyDevices: Sendable {

    // MARK: Dependencies

    /// The HTTP transport (real or stub). Used for all four mutations.
    let transport: any EspressoTransporting

    /// Actor holding identity state (lastToken, externalId). Mutations update it on success.
    let store: EspressoStore

    /// Auto-collected device fields (device_id, app_version, os_version, timezone, locale).
    /// Dev-provided values override auto-collected ones.
    let deviceInfo: DeviceInfo

    /// Push provider. Sent as "apns" or "fcm" in register; NEVER sent as empty string.
    let provider: EspressoProvider

    /// Optional lifecycle tracker for recording identity transitions.
    /// When set (production path via `init(runtime:)`), `identify` and `unregister`
    /// automatically emit "identity" lifecycle events after successful mutations.
    /// When nil (most unit tests, which test transport/store in isolation), no lifecycle
    /// event is emitted — the `lifecycleTracker` parameter overrides this if provided.
    let lifecycleTracker: LifecycleTracker?

    /// Keychain store for persisting pushToken and signing_secret so the
    /// NSE can read them from the App Group Keychain (separate process, afterFirstUnlock).
    /// `nil` in unit tests that do not need Keychain persistence.
    let keychainStore: KeychainStore?

    /// ECDSA signer — when non-nil, register() includes
    /// `signing_public_key` (SPKI-DER base64) and `signing_key_type: "ecdsa_p256"` in the
    /// register body so the server stores the public key for signature verification.
    let signer: (any SigningKeyProviding)?

    /// The `sdk` value `register` sends: this is the native iOS SDK.
    static let nativeSdkMarker = "ios-native"

    /// The markers of the SDKs that wrap this one, by the name `EspressoConfig.wrapperSdk` takes.
    static let wrapperMarkers: Set<String> = ["flutter"]

    /// The `sdk` value for the wrapper the config names: the wrapper itself when this SDK knows it, `ios-native` for
    /// `nil` and for a name it does not know (the server would refuse that one with 400 `invalid_sdk`).
    static func markerFor(wrapper: String?) -> String {
        if let wrapper, wrapperMarkers.contains(wrapper) { return wrapper }
        return nativeSdkMarker
    }

    /// The `sdk` value this instance sends: `ios-native`, or the marker of the wrapper that runs this SDK.
    let sdkMarker: String

    /// How `register` and `identify` retry a failure that can pass: the running SDK
    /// passes `.standard`; a unit test that does not ask for retry gets one try.
    let retry: RetryPolicy

    /// Runs the calls that carry the identity token and renews it once when it expired.
    /// The running SDK shares one with the preferences and the erasure; a unit test that does not
    /// pass one gets a renewal with no provider over the same store.
    let identityTokens: IdentityTokenRenewal

    /// The language the app chose with `setLanguage`: the only value the top-level `language` of a registration ever
    /// carries. Kept in the Keychain while the SDK may talk to the server, so it survives a relaunch; a registration
    /// with no choice carries none, and the server fills it from `metadata.locale`.
    let languageChoice: LanguageChoice

    /// The device id after a confirmed erase of the device (`wipeLocalData`, `forgetDevice`): a new device starts with a
    /// new id. `nil` until then, so `deviceInfo.deviceId` is the id.
    private let newDeviceId = LockedValue<String?>(nil)

    /// The id `register` sends: the one of `deviceInfo`, or the new one a confirmed erase started.
    var currentDeviceId: String { newDeviceId.withLock { $0 } ?? deviceInfo.deviceId }

    /// Start a new device: `register` sends `id` from now on.
    func startNewDevice(id: String) { newDeviceId.withLock { $0 = id } }

    /// The one erase attempt of `wipeLocalData` that is under way: a register waits for its answer.
    let eraseGate = DeviceEraseGate()

    /// The push tokens a failed switch may have left linked to the previous user.
    let unlinkMark: UnlinkMark

    /// One identity change at a time.
    private let identityLock = IdentityLock()

    /// The attempt started by `attemptUnlinkAtStartUp`, which an identify waits for.
    private let unlinkStartUp = LockedValue<Task<Void, Never>?>(nil)

    /// The time zone the device registered with last: the one `register` sends once the zone changed.
    let timeZoneState = TimeZoneState()

    /// The attestation that follows a registration when `EspressoConfig.attestAfterRegister` is on.
    let afterRegisterAttestation = AfterRegisterAttestation()

    // MARK: Init

    /// Testable init — accepts mock transport and store.
    ///
    /// - Parameters:
    ///   - transport:         The HTTP transport (real or stub).
    ///   - store:             The actor holding identity state.
    ///   - deviceInfo:        Collected device fields.
    ///   - provider:          Push provider (.apns for APNs, .fcm for Firebase iOS).
    ///   - lifecycleTracker:  Optional; when set, identify/unregister emit lifecycle events.
    ///   - keychainStore:     Optional; when set, register writes pushToken/signing_secret to Keychain.
    init(
        transport: any EspressoTransporting,
        store: EspressoStore,
        deviceInfo: DeviceInfo,
        provider: EspressoProvider = .apns,
        lifecycleTracker: LifecycleTracker? = nil,
        keychainStore: KeychainStore? = nil,
        signer: (any SigningKeyProviding)? = nil,
        retry: RetryPolicy = .none,
        identityTokens: IdentityTokenRenewal? = nil,
        sdkMarker: String = EspressoNotifyDevices.nativeSdkMarker
    ) {
        self.sdkMarker        = sdkMarker
        self.transport        = transport
        self.store            = store
        self.deviceInfo       = deviceInfo
        self.provider         = provider
        self.lifecycleTracker = lifecycleTracker
        self.keychainStore    = keychainStore
        self.unlinkMark       = UnlinkMark(keychain: keychainStore?.appOnly())
        self.signer           = signer
        self.retry            = retry
        self.identityTokens   = identityTokens ?? .make(provider: nil, store: store, keychainStore: keychainStore)
        self.languageChoice   = LanguageChoice(
            restoring: keychainStore?.string(forKey: KeychainStore.Keys.language))
    }

    // MARK: - register

    /// Register an APNs (or FCM) push token with the backend.
    ///
    /// - Sends `pushToken` (camelCase), `platform:"ios"`, `provider:"apns"` (or "fcm")
    ///   plus device metadata fields and optional user traits.
    /// - Persists the token in `store.lastToken` on success.
    /// - THROWS on any non-2xx response (HTTP errors, network errors).
    ///
    /// Call on every app launch — the backend upserts the token row.
    /// This refreshes `app_version`, `os_version`, `timezone` and detects token rotation.
    ///
    /// A `user` other than the one the device is identified as makes the call a switch of user, which fails closed
    /// as ``identify(externalId:user:identityToken:metadata:)`` describes, with this request in place of the identify.
    ///
    /// - Parameters:
    ///   - token: Hex-encoded APNs token or FCM registration token.
    ///   - providerOverride: Which provider issued `token` (`apns` or `fcm`). Defaults to
    ///               `EspressoConfig.provider`. The backend refuses a token whose shape does not
    ///               match its provider (an APNs hex token as `fcm`, for example).
    ///   - user:  Optional user traits (external_id, name) to link at registration time.
    ///   - metadata: Optional free-form device metadata (JSON values only). It is merged over the
    ///               values the SDK collects (`os_version`, `locale`, `app_version`): yours win. The
    ///               merged object may be at most 4096 bytes serialized (React Native parity).
    /// - Returns: The HTTP status code (200 on success).
    /// - Throws: `EspressoNotifyError.http` on non-2xx, `EspressoNotifyError.transport` on network failure.
    @discardableResult
    public func register(
        token: String,
        provider providerOverride: EspressoProvider? = nil,
        user: EspressoNotifyUserTraits? = nil,
        metadata: [String: Any]? = nil
    ) async throws -> Int {
        let provider = providerOverride ?? self.provider

        // A `wipeLocalData` that is erasing the device on the server answers first: the register after it goes
        // out under the id and the key the answer leaves. Nothing is held when no wipe is under way.
        await eraseGate.settled()

        guard let externalId = user?.externalId, !externalId.isEmpty else {
            // No user: no switch. A switch under way ends first, so this register carries nothing of it.
            await identityLock.settled()
            return try await sendRegister(token: token, provider: provider, user: user, metadata: metadata)
        }
        await settleUnlinkStartUp()
        return try await oneIdentityChange {
            guard let previous = await store.externalId, previous != externalId else {
                return try await sendRegister(token: token, provider: provider, user: user, metadata: metadata)
            }
            // A register of another user is a switch: the gates and the arguments are read inside it.
            var status = 200
            try await switchUser(from: previous, to: externalId, requestToken: token,
                                 lifecycleTracker: self.lifecycleTracker) { _ in
                status = try await sendRegister(token: token, provider: provider, user: user, metadata: metadata)
            }
            return status
        }
    }

    /// The register request and what the SDK keeps once the server accepted it. It detects no switch: `register`
    /// does, and holds `identityLock` for a register with a user.
    private func sendRegister(
        token: String,
        provider: EspressoProvider,
        user: EspressoNotifyUserTraits?,
        metadata: [String: Any]?
    ) async throws -> Int {
        // An argument the server would refuse is refused here, before any request.
        try Self.validateMetadata(metadata, operation: "register")

        // Consent gate.
        // When requireConsent=true and consent has not yet been given, register must not
        // transmit PII (device_id, locale, timezone, external_id) to the backend.
        // Throw EspressoNotifyError.consentRequired so the caller knows to retry after consent.
        // Note: TokenRefreshObserver calls register directly and bypasses this check — token
        // rotation is infrastructure, not PII (see EspressoStore.setConsentGiven comment).
        if let refusal = await gateRefusal() { throw refusal }

        // Build request body.
        // CRITICAL: key is "pushToken" (camelCase)
        var body: [String: Any] = [
            "pushToken": token,   // camelCase — matched to JSON binding tag in controller
            "platform": "ios",
        ]

        // Device metadata fields (all snake_case, top-level)
        let deviceId = currentDeviceId
        body["device_id"] = deviceId
        if let appVersion = deviceInfo.appVersion {
            body["app_version"] = appVersion
        }
        body["os_version"] = deviceInfo.osVersion
        body["timezone"]   = timeZoneState.value ?? deviceInfo.timezone
        // Which phone the user has: the brand and the marketing name of the model.
        // They travel top-level, beside app_version and os_version; a device that reports none sends neither.
        if !deviceInfo.deviceBrand.isEmpty { body["device_brand"] = deviceInfo.deviceBrand }
        if !deviceInfo.deviceModel.isEmpty { body["device_model"] = deviceInfo.deviceModel }
        // The top-level `language` is the explicit choice of the app (`setLanguage`) and nothing else: the language
        // of the device goes in `metadata.locale` below (the shared locale contract).
        if let chosen = languageChoice.value { body["language"] = chosen }

        // metadata sub-object: the API contract requires app_version and os_version to be sent
        // both top-level AND inside a "metadata" sub-object, plus locale (BCP-47) in metadata.
        // timezone and device_id are top-level only (not duplicated in metadata).
        var metadataSubObject: [String: Any] = [
            "os_version": deviceInfo.osVersion,
            "locale":     deviceInfo.locale,  // BCP-47: the preferred language of the device, with its region
        ]
        if let appVersion = deviceInfo.appVersion {
            metadataSubObject["app_version"] = appVersion
        }
        // Developer values take precedence over the collected ones (React Native: spread last).
        for (key, value) in metadata ?? [:] { metadataSubObject[key] = value }
        try Self.validateMetadata(metadataSubObject, operation: "register")
        body["metadata"] = metadataSubObject

        // provider — omit entirely when empty/unknown (back-compat: missing defaults to "expo" in DB)
        // provider MUST be sent for APNs/FCM native delivery
        body["provider"] = provider.rawValue

        // SDK marker: tell the backend which SDK registered this token. The backend
        // stores it on the token (`ios-native`, `android-native`, `react-native`, `web`); a value
        // it does not know is refused with 400 `invalid_sdk` (fixture error_400_invalid_sdk.json).
        body["sdk"] = sdkMarker

        // Include ECDSA public key so the server stores it for signature verification.
        // Only included when signing is enabled (signer != nil).
        // Asking for the public key makes the key on the first run, before this request is signed with it:
        // the server checks the first register of a new device against the key in its body.
        // With no key the body carries none and the register goes unsigned.
        if let signerInstance = signer,
           let pubKey = try? signerInstance.getPublicKeyBase64() {
            body["signing_public_key"] = pubKey
            body["signing_key_type"]   = "ecdsa_p256"
        }

        // User traits (optional)
        if let u = user {
            var userDict: [String: Any] = [:]
            if let eid = u.externalId { userDict["external_id"] = eid }
            if let name = u.name      { userDict["name"] = name }
            if !userDict.isEmpty { body["user"] = userDict }
        }
        // The identity token: top level, only with a user and only when there is one.
        let hasUser = user?.externalId != nil
        nonisolated(unsafe) let baseBody = body   // never changed after this line

        // If the transport supports sendDecodable (production EspressoTransport), use it
        // to decode the register response and handle signing_secret if present.
        // If not (stub transports in tests), fall back to send() which returns just the status.
        let transport = self.transport
        let retry = self.retry
        // A failure that can pass (no network, 408, 429, 5xx) is tried again; a 401
        // `identity_token_expired` is renewed once by `identityTokens` and sent again.
        let (status, signingSecret): (Int, String?) = try await identityTokens.run(
            externalId: user?.externalId, token: user?.identityToken
        ) { token in
            var sent = baseBody
            if hasUser, let token { sent["identity_token"] = token }
            let request = EspressoRequest(
                method: "POST", path: "/v1/devices/register", body: try JSONSerialization.data(withJSONObject: sent))
            if let decodable = transport as? EspressoTransportingWithBody {
                let resp: RegisterResponse = try await retry.run {
                    try await decodable.sendDecodable(request, op: "register")
                }
                return (200, resp.signingSecret)
            }
            return (try await retry.run { try await transport.send(request, op: "register") }, nil)
        }

        // Persist token on success.
        await store.setLastToken(token)
        // And the device fields, never the user, so `setLanguage` can register the device again (memory only).
        await store.setRegisteredDevice(RegisteredDevice(token: token, provider: provider, metadata: metadata))
        EspressoLog.info("device registered (provider: \(provider.rawValue))")
        await persistLanguageChoice()

        // Write pushToken to App Group Keychain (synchronous) so the NSE
        // can read it from a separate process (afterFirstUnlock access).
        // NEVER log the token.
        keychainStore?.set(token, forKey: KeychainStore.Keys.pushToken)

        // A register that links a user identifies the device, so the user (and the token the
        // server accepted) is kept like after `identify`: a token rotation identifies it again.
        if let externalId = user?.externalId, !externalId.isEmpty {
            await rememberIdentity(externalId: externalId, identityToken: await identityTokens.token(for: externalId))
            // The token is this user's now: nothing of an earlier link of it is left to release.
            unlinkMark.remove(token)
        }

        // Persist signing_secret synchronously to Keychain immediately after
        // the register response — synchronous write prevents process-death data loss.
        // signing_secret is returned at most once per (project_id, device_id) pair (create-only
        // server-side); subsequent registers for the same device_id do NOT re-provision.
        // NEVER log the signing_secret.
        if let secret = signingSecret, !secret.isEmpty {
            keychainStore?.set(secret, forKey: KeychainStore.Keys.signingSecret)
        }

        // Off the caller's path, only while the SDK may talk to the server.
        if !(await store.communicationBlocked) { afterRegisterAttestation.registered(deviceId: deviceId) }

        return status
    }

    // MARK: - setLanguage

    /// Sets the language the app lets the person choose, a BCP-47 tag such as `"pt-BR"` or `"es"`, and sends it as the
    /// `language` of the device and of its user.
    ///
    /// It is the only way `language` is written: the SDK never fills it with the language of the device, which travels
    /// apart as `metadata.locale` (the first of `Locale.preferredLanguages`, with its region).
    ///
    /// A device this process already registered gets the new choice at once, in a new registration with the same device
    /// fields and the user the SDK holds at that moment, with the token kept for that user (never the user of the earlier
    /// registration). Before that, and after `unregister`, the choice goes with the next `register`. The SDK keeps the
    /// choice on the device (in the Keychain, while it may talk to the server), so it survives a relaunch; `forgetDevice`
    /// and `wipeLocalData` erase it with the rest.
    /// Passing `nil` (or an empty text) forgets the choice and sends nothing: later registrations carry no `language`
    /// and the server fills it from `metadata.locale`. `_` is read as `-`.
    ///
    /// - Throws: `EspressoNotifyError.invalidArgument` when the text is not a BCP-47 language tag (letters, digits and
    ///   hyphens, at most 16 characters); the previous choice stays. When the registration it sends fails, the choice is
    ///   kept and the error of `register` is thrown (`.http`, `.transport`, `.consentRequired`, `.sdkDisabled`).
    public func setLanguage(_ language: String?) async throws {
        let changed: Bool
        do {
            changed = try languageChoice.set(language)
        } catch {
            // One warning, with no text the app passed: a refused tag leaves the previous choice.
            EspressoLog.warn("setLanguage refused: not a BCP-47 language tag; the previous choice stays")
            throw error
        }
        await persistLanguageChoice()
        guard changed, languageChoice.value != nil, let device = await store.registeredDevice else { return }
        try await registerAgain(device)
    }

    /// Registers the device again with the fields of its last registration and the user the SDK holds now, never the
    /// user of the earlier registration: a logout or an identify of another user since then decides who it is for.
    private func registerAgain(_ device: RegisteredDevice) async throws {
        await eraseGate.settled()
        await settleUnlinkStartUp()
        // The user is read and sent as one identity change, so a switch cannot come between the two.
        try await oneIdentityChange {
            var user: EspressoNotifyUserTraits?
            if let externalId = await store.externalId, !externalId.isEmpty {
                user = EspressoNotifyUserTraits(externalId: externalId)
            }
            _ = try await sendRegister(token: device.token, provider: device.provider, user: user,
                                       metadata: device.metadata)
        }
    }

    /// Writes the choice to the Keychain, or removes it, only while the SDK may talk to the server: with consent
    /// missing the SDK keeps nothing, and the choice stays in memory until a registration after consent writes it.
    private func persistLanguageChoice() async {
        guard let keychainStore, !(await store.needsConsentGate) else { return }
        if let tag = languageChoice.value {
            keychainStore.set(tag, forKey: KeychainStore.Keys.language)
        } else {
            keychainStore.delete(forKey: KeychainStore.Keys.language)
        }
    }

    // MARK: - Time zone change

    /// The device changed its time zone: the next registration carries the new one and, when the device is registered
    /// and the SDK may talk to the server, one registration goes now. There is no `setTimezone`: the zone always
    /// comes from the device. Nothing is sent while consent is missing or the SDK is disabled, and nothing when the
    /// zone is the one already sent. A registration that fails is only logged: the next one carries the zone.
    func timeZoneDidChange(to zone: String) async {
        let previous = timeZoneState.value ?? deviceInfo.timezone
        guard zone != previous else { return }
        timeZoneState.set(zone)
        guard !(await store.communicationBlocked), let device = await store.registeredDevice else { return }
        do {
            try await registerAgain(device)
        } catch {
            EspressoLog.info("time zone resend failed; the next registration carries it")
        }
    }

    // MARK: - identify

    /// Link the current device token to a named user (ANONYMOUS → IDENTIFIED).
    ///
    /// - Sends `pushToken` (the currently registered token) and `user.external_id`.
    /// - Persists `externalId` in the store and the Keychain on success; an "identity" lifecycle
    ///   event follows (best effort).
    /// - Retries a failure that can pass (no network, 408, 429, 5xx) before it throws.
    ///
    /// Identifying again with another id switches the user with this one call: `unregister` before it is optional.
    /// Before the call the SDK sends the events still waiting on the device once, while the token is still the previous
    /// user's, and deletes the ones it could not send: they are never credited to the new user.
    ///
    /// When the switch fails, for any reason (the server, the network, a refused argument, missing consent or a
    /// disabled SDK), the previous user is signed out on the device as by ``unregister(token:)``, the SDK asks the
    /// server to detach the device from them, and this call throws its own error. If the server could not be reached
    /// for that, the SDK asks again at the next start of the app or before the next identify. The same applies to a
    /// ``register(token:provider:user:metadata:)`` that carries another user.
    ///
    /// - Parameters:
    ///   - externalId:   Your identifier of the user (required).
    ///   - user:         Optional traits: the display name, or an `identityToken`.
    ///   - identityToken: The signed token that proves `externalId` belongs to the caller (see
    ///                   `EspressoNotifyUserTraits.identityToken`). Sent as `identity_token`. The SDK
    ///                   keeps it with the user so a token rotation identifies the user again with
    ///                   it, asks `EspressoConfig.identityTokenProvider` for a new one once when the
    ///                   server says it expired, and forgets it on a logout.
    ///   - metadata:     Optional free-form user metadata (JSON values only), sent as
    ///                   `user.metadata` and merged into the user's metadata on the server. At most
    ///                   4096 bytes serialized; a larger or non-JSON value throws
    ///                   `EspressoNotifyError.invalidArgument` and nothing is sent.
    /// - Throws: `EspressoNotifyError.http` on non-2xx (404: the token is not registered yet),
    ///   `.transport` on a network failure, `.consentRequired`, `.sdkDisabled`, `.invalidArgument`.
    public func identify(
        externalId: String,
        user: EspressoNotifyUserTraits? = nil,
        identityToken: String? = nil,
        metadata: [String: Any]? = nil
    ) async throws {
        try await identify(externalId: externalId, user: user, identityToken: identityToken,
                           metadata: metadata, lifecycleTracker: nil)
    }

    /// Internal form of `identify` that takes an explicit lifecycle tracker (tests inject one).
    func identify(
        externalId: String,
        user: EspressoNotifyUserTraits? = nil,
        identityToken: String? = nil,
        metadata: [String: Any]? = nil,
        lifecycleTracker: LifecycleTracker?
    ) async throws {
        await settleUnlinkStartUp()
        try await oneIdentityChange {
            // Capture old externalId BEFORE mutation for lifecycle "from" value.
            let oldExternalId = await store.externalId
            // The "identity" lifecycle event (SILENT — never throws). Explicit parameter takes
            // precedence over the stored tracker (test seam).
            let tracker = lifecycleTracker ?? self.lifecycleTracker

            if let oldExternalId, oldExternalId != externalId {
                // A switch of user: the arguments and the gates are read inside it, so a refusal fails closed.
                try await switchUser(from: oldExternalId, to: externalId, requestToken: nil,
                                     lifecycleTracker: tracker) { pushToken in
                    try Self.validateMetadata(metadata, operation: "identify")
                    try await sendIdentify(pushToken: pushToken, externalId: externalId, user: user,
                                           identityToken: identityToken, metadata: metadata)
                }
                return
            }

            try Self.validateMetadata(metadata, operation: "identify")
            // Consent gate — identify transmits PII (externalId, pushToken).
            if let refusal = await gateRefusal() { throw refusal }
            await releaseMarked()
            try await sendIdentify(pushToken: await store.lastToken ?? "", externalId: externalId, user: user,
                                   identityToken: identityToken, metadata: metadata)
            // Emitted AFTER the store is updated so that if the process dies here, the store already reflects
            // the new identity.
            await tracker?.recordIdentityLifecycle(old: oldExternalId, new: externalId)
        }
    }

    /// Identify the user the SDK holds on the token it holds now, after the token rotated. The user is read inside the
    /// identity change, so a logout or a switch that came meanwhile decides who it is, and it is never a switch.
    func identifyStoredUser() async throws {
        await settleUnlinkStartUp()
        try await oneIdentityChange {
            guard let externalId = await store.externalId else { return }
            let identityToken = await store.identityToken
            if let refusal = await gateRefusal() { throw refusal }
            await releaseMarked()
            try await sendIdentify(pushToken: await store.lastToken ?? "", externalId: externalId, user: nil,
                                   identityToken: identityToken, metadata: nil)
        }
    }

    /// The identify request, with its retries and the one renewal of the identity token, and what the SDK keeps
    /// once the server accepted it.
    private func sendIdentify(
        pushToken: String,
        externalId: String,
        user: EspressoNotifyUserTraits?,
        identityToken: String?,
        metadata: [String: Any]?
    ) async throws {
        // Build request body
        // CRITICAL: key is "pushToken" (camelCase)
        var body: [String: Any] = [
            "pushToken": pushToken,  // camelCase
        ]

        // user object: external_id is required; name is optional
        var userDict: [String: Any] = ["external_id": externalId]
        if let n = user?.name { userDict["name"] = n }
        if let metadata { userDict["metadata"] = metadata }
        // Merge caller-provided metadata if any (user.metadata is also supported by the backend)
        body["user"] = userDict
        // The identity token, top level next to `pushToken`; renewed once when it expired.
        nonisolated(unsafe) let baseBody = body   // never changed after this line
        let transport = self.transport
        let retry = self.retry
        _ = try await identityTokens.run(externalId: externalId, token: identityToken ?? user?.identityToken) { token in
            var sent = baseBody
            if let token { sent["identity_token"] = token }
            let request = EspressoRequest(
                method: "POST", path: "/v1/devices/identify", body: try JSONSerialization.data(withJSONObject: sent))
            return try await retry.run { try await transport.send(request, op: "identify") }
        }

        // Update identity state on success (ANONYMOUS → IDENTIFIED or re-identify), and keep the
        // token with it (the Keychain copy is what the NSE and a relaunch read).
        await rememberIdentity(externalId: externalId, identityToken: await identityTokens.token(for: externalId))
        // The token is this user's now: nothing of an earlier link of it is left to release.
        unlinkMark.remove(pushToken)
        EspressoLog.info("user identified")
    }

    // MARK: - Switch of user

    /// The one warning of an unregister that did not release a token. A fixed text: no id, token or answer is ever in it.
    static let notUnlinkedWarning = "unlink_not_confirmed: the server did not confirm that the device left the previous user; the SDK tries again at the next start or identify."

    /// The switch from `previous` to `next`. The caller holds `identityLock`.
    ///
    /// 1. An older unlink mark gets its attempt.
    /// 2. The writes and the flush already asked end, every pending entry is recorded as the previous user's, and no
    ///    other send goes until the switch ends.
    /// 3. One attempt sends them while the token is still the previous user's; right after it every one still pending
    ///    is deleted. A switch the consent or disabled gate refuses deletes them with no attempt.
    /// 4. The unlink mark is written, before the request goes out and before anything of the previous user is cleared.
    /// 5. `link`, the request. Success: it stored the new user and ended the mark of its token; lifecycle from the
    ///    previous user to the new one.
    /// 6. Failure, any error: the previous user is cleared on the phone like a logout, one unregister of the token the
    ///    request used is sent (200 or 404 `token_not_found` ends the mark and records lifecycle from the previous user
    ///    to none; anything else leaves the mark), and the error of the call reaches the app unchanged.
    ///
    /// - Parameters:
    ///   - requestToken: The token a register sends; `nil` for an identify, which uses the stored one.
    ///   - link: Sends the request with the push token it is given.
    private func switchUser(
        from previous: String,
        to next: String,
        requestToken: String?,
        lifecycleTracker: LifecycleTracker?,
        link: (String) async throws -> Void
    ) async throws {
        await releaseMarked()
        let refusal = await gateRefusal()
        await store.beginUserSwitch()
        do {
            if refusal == nil { await store.flushUserSwitch() }
            await store.discardPreviousUserEntries()
            let stored = await store.lastToken ?? ""
            // Written ahead: from here on a process that dies finds it. With no token nothing is marked.
            unlinkMark.add([stored, requestToken ?? ""])
            if let refusal {
                await signOutLocally()
                // The unregister waits for the gates to open.
                UnlinkStartUp.arm()
                throw refusal
            }
            let used = requestToken ?? stored
            do {
                try await link(used)
            } catch {
                await failSwitch(from: previous, token: used, lifecycleTracker: lifecycleTracker)
                throw error
            }
            await lifecycleTracker?.recordIdentityLifecycle(old: previous, new: next)
        } catch {
            await store.endUserSwitch()
            throw error
        }
        await store.endUserSwitch()
    }

    /// What follows a switch whose request failed: `previous` leaves the phone, and one unregister takes `token` away
    /// from them.
    private func failSwitch(from previous: String, token: String, lifecycleTracker: LifecycleTracker?) async {
        await signOutLocally()
        guard !token.isEmpty else { return }
        if await store.communicationBlocked {
            UnlinkStartUp.arm()
            return
        }
        if await release(token) {
            await lifecycleTracker?.recordIdentityLifecycle(old: previous, new: nil)
        }
    }

    // MARK: - Unlink mark

    /// A switch the last run of the app did not finish: a user still stored while the unlink mark names the stored
    /// push token (or there is none) is cleared, so the device starts anonymous. It sends nothing. A mark that only
    /// names an older token leaves the user, who linked the current one since.
    static func signOutInterruptedSwitch(keychain: KeychainStore) {
        guard UnlinkStartUp.isDue else { return }
        let marked = UnlinkMark(keychain: keychain.appOnly()).tokens
        guard !marked.isEmpty else { return }
        let stored = keychain.string(forKey: KeychainStore.Keys.pushToken) ?? ""
        guard stored.isEmpty || marked.contains(stored) else { return }
        keychain.delete(forKey: KeychainStore.Keys.identity)
        keychain.delete(forKey: KeychainStore.Keys.identityToken)
    }

    /// The start check of the unlink mark: the first time the SDK may talk to the server in a process, one unregister
    /// per marked token. Returns at once; an identify waits for it. It does nothing while the SDK may not communicate,
    /// and stays due until it may. There is no timer.
    func attemptUnlinkAtStartUp() {
        unlinkStartUp.withLock { (slot: inout Task<Void, Never>?) in
            let before = slot
            slot = Task {
                await before?.value
                guard UnlinkStartUp.isDue, !(await store.communicationBlocked), UnlinkStartUp.take() else { return }
                await oneIdentityChange { await releaseMarked() }
            }
        }
    }

    /// Returns when the attempt started by `attemptUnlinkAtStartUp` has its answer (at once when none was started).
    func settleUnlinkStartUp() async {
        await unlinkStartUp.withLock { $0 }?.value
    }

    /// One unregister per marked token, when the SDK may communicate. It sends nothing else.
    private func releaseMarked() async {
        if await store.communicationBlocked { return }
        for token in unlinkMark.tokens { _ = await release(token) }
    }

    /// One unregister of `token`; `true` when the server released it, which ends its mark. Never throws.
    private func release(_ token: String) async -> Bool {
        do {
            try await sendUnregister(token)
        } catch {
            guard Self.isUnknownToken(error) else {
                EspressoLog.warn(Self.notUnlinkedWarning)
                return false
            }
        }
        unlinkMark.remove(token)
        return true
    }

    /// The unregister request of `token`.
    private func sendUnregister(_ token: String) async throws {
        // CRITICAL: key is "pushToken" (camelCase)
        let body = try JSONSerialization.data(withJSONObject: ["pushToken": token])
        _ = try await transport.send(
            EspressoRequest(method: "POST", path: "/v1/devices/unregister", body: body), op: "unregister")
    }

    /// Whether the server says it holds no such token: nothing is linked to it any more.
    private static func isUnknownToken(_ error: Error) -> Bool {
        if case EspressoNotifyError.http(404, let code, _, _) = error { return code == "token_not_found" }
        return false
    }

    /// Why the SDK may not make a call now (consent, disabled), or `nil`.
    private func gateRefusal() async -> EspressoNotifyError? {
        if await store.sdkDisabled { return .sdkDisabled }
        if await store.needsConsentGate { return .consentRequired }
        return nil
    }

    /// Runs `change` once the identity changes asked before it have ended.
    private func oneIdentityChange<T>(_ change: () async throws -> T) async rethrows -> T {
        await identityLock.acquire()
        do {
            let result = try await change()
            await identityLock.release()
            return result
        } catch {
            await identityLock.release()
            throw error
        }
    }

    // MARK: - unregister

    /// Anonymize the device — clears user_id server-side (the logout).
    ///
    /// The token row is NOT deleted (use `EspressoNotify.forgetDevice(identityToken:externalId:)` for erasure).
    /// The device keeps receiving broadcast pushes but not personalized ones. The device id, the
    /// push token and the signing key stay; only the user and the identity token are cleared.
    /// The identity token is dropped from memory and the Keychain whatever the server answers: a
    /// logout leaves no token of the user behind.
    /// An "identity" lifecycle event follows (best effort).
    ///
    /// - Parameter token: The push token to anonymize.
    /// - Throws: `EspressoNotifyError.http` on non-2xx (404: token not found), `.transport` on a
    ///   network failure, `.consentRequired`, `.sdkDisabled`.
    public func unregister(token: String) async throws {
        try await unregister(token: token, lifecycleTracker: nil)
    }

    /// Internal form of `unregister` that takes an explicit lifecycle tracker (tests inject one).
    func unregister(
        token: String,
        lifecycleTracker: LifecycleTracker?
    ) async throws {
        try await oneIdentityChange {
            // Consent gate — unregister transmits pushToken (PII-adjacent).
            if let refusal = await gateRefusal() { throw refusal }

            // Capture old externalId BEFORE mutation for lifecycle "from" value.
            let oldExternalId = await store.externalId

            do {
                try await sendUnregister(token)
            } catch {
                if Self.isUnknownToken(error) { unlinkMark.remove(token) }
                // The logout is the app's decision: no token of the user stays, even when the server
                // did not answer, and no later `setLanguage` registers the device for anyone.
                await forgetIdentityTokens()
                await store.setRegisteredDevice(nil)
                throw error
            }
            unlinkMark.remove(token)

            // Update identity state on success: IDENTIFIED → ANONYMOUS
            // A logout clears the user and the token and nothing else: the device id, the signing key
            // and the push token stay, so signed routes keep matching the token's device
            // (React Native parity).
            await signOutLocally()

            // Emit "identity" lifecycle event (SILENT — never throws).
            // `to` is nil because the device is now anonymous.
            // Explicit parameter takes precedence over the stored tracker (test seam).
            let tracker = lifecycleTracker ?? self.lifecycleTracker
            if let tracker {
                await tracker.recordIdentityLifecycle(old: oldExternalId, new: nil)
            }
        }
    }

    /// Tell the server to forget the user of an OLD push token after the token rotated.
    ///
    /// Unlike `unregister(token:)` (the logout) it changes nothing on the device: the user stays
    /// identified, because the rotation identifies them again on the new token.
    func releaseToken(_ token: String) async throws {
        if await store.needsConsentGate { throw EspressoNotifyError.consentRequired }
        do {
            try await sendUnregister(token)
        } catch {
            if Self.isUnknownToken(error) { unlinkMark.remove(token) }
            throw error
        }
        unlinkMark.remove(token)
    }

    // MARK: - updateMetadata

    /// Replace the stored device metadata object.
    ///
    /// - Replaces (not merges) the existing metadata object on the backend.
    /// - Max 4096 bytes serialized.
    /// - THROWS on any non-2xx response.
    ///
    /// Uses the current push token from the store (the last token passed to register).
    ///
    /// - Parameter metadata: Free-form key-value dictionary (max 4096 bytes JSON-serialized).
    /// - Throws: `EspressoNotifyError.http` on non-2xx, `EspressoNotifyError.transport` on network failure.
    public func updateMetadata(_ metadata: [String: Any]) async throws {
        try Self.validateMetadata(metadata, operation: "updateMetadata")
        // Consent gate — updateMetadata transmits pushToken and user metadata (PII).
        if await store.sdkDisabled { throw EspressoNotifyError.sdkDisabled }
        if await store.needsConsentGate {
            throw EspressoNotifyError.consentRequired
        }

        // Get current push token from store
        let pushToken = await store.lastToken ?? ""

        // Build request body
        // CRITICAL: key is "push_token" (snake_case)
        // This is the ONLY endpoint that uses snake_case for the token field.
        let body: [String: Any] = [
            "push_token": pushToken,  // snake_case — different from register/identify/unregister!
            "metadata": metadata,
        ]

        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let request  = EspressoRequest(method: "PUT", path: "/v1/devices/metadata", body: bodyData)

        _ = try await transport.send(request, op: "metadata")
    }

    // MARK: - Identity bookkeeping

    /// Keep the identified user and the token the server accepted, in memory and in the Keychain.
    private func rememberIdentity(externalId: String, identityToken: String?) async {
        await store.setExternalId(externalId)
        await store.setIdentityToken(identityToken, keychainStore: keychainStore)
        keychainStore?.set(externalId, forKey: KeychainStore.Keys.identity)
    }

    /// The user leaves the phone as at a logout: external id, identity tokens and the Keychain copy of both. No
    /// later `setLanguage` registers the device for them.
    private func signOutLocally() async {
        await store.setRegisteredDevice(nil)
        await store.setExternalId(nil)
        await forgetIdentityTokens()
        // Clear identity from Keychain (anonymous transition).
        keychainStore?.delete(forKey: KeychainStore.Keys.identity)
    }

    /// The logout: no identity token stays in memory (the renewal), in the store or in the Keychain.
    private func forgetIdentityTokens() async {
        await identityTokens.clear()
        await store.setIdentityToken(nil, keychainStore: keychainStore)
    }

    /// The most serialized bytes of a metadata object (the server refuses more with 400
    /// `metadata_too_large`; React Native checks it before the call).
    static let maxMetadataBytes = 4096

    /// Metadata must be JSON values and fit in 4096 bytes serialized. Throws
    /// `EspressoNotifyError.invalidArgument` before anything is sent. `nil` is fine.
    static func validateMetadata(_ metadata: [String: Any]?, operation: String) throws {
        guard let metadata else { return }
        guard JSONSerialization.isValidJSONObject(metadata),
              let data = try? JSONSerialization.data(withJSONObject: metadata) else {
            throw EspressoNotifyError.invalidArgument("\(operation): the metadata must hold only JSON values (strings, numbers, booleans, null, arrays, dictionaries)")
        }
        if data.count > maxMetadataBytes {
            throw EspressoNotifyError.invalidArgument("\(operation): the metadata is \(data.count) bytes serialized; the limit is \(maxMetadataBytes)")
        }
    }
}

// MARK: - RegisteredDevice

/// What `register` sent about the device and the server accepted, without the user: the part `setLanguage` sends again.
/// The metadata is kept serialized (JSON values only, at most 4096 bytes: `validateMetadata` held it), so the record
/// is `Sendable`.
struct RegisteredDevice: Sendable {
    let token: String
    let provider: EspressoProvider
    private let metadataJSON: Data?

    init(token: String, provider: EspressoProvider, metadata: [String: Any]?) {
        self.token = token
        self.provider = provider
        self.metadataJSON = metadata.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
    }

    /// The metadata the app passed to `register`, or nil.
    var metadata: [String: Any]? {
        metadataJSON.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }
}

// MARK: - LanguageChoice

/// The explicit language of the app (`EspressoNotifyDevices.setLanguage`), safe to read from any task.
///
/// `@unchecked Sendable` is justified: the only stored state is the tag, and every access holds the lock.
final class LanguageChoice: @unchecked Sendable {
    private let lock = NSLock()
    private var tag: String?

    init(restoring stored: String? = nil) {
        tag = (try? Self.normalized(stored)) ?? nil
    }

    /// Forgets the choice (the local data was erased).
    func reset() {
        lock.lock(); defer { lock.unlock() }
        tag = nil
    }

    /// The tag of the last `set`, or nil while the app chose none.
    var value: String? {
        lock.lock(); defer { lock.unlock() }
        return tag
    }

    /// Stores the normalized tag; nil and an empty text forget it. Throws, keeping the old tag, for what is not a tag.
    /// Returns whether the choice changed.
    @discardableResult
    func set(_ language: String?) throws -> Bool {
        let next = try Self.normalized(language)
        lock.lock(); defer { lock.unlock() }
        let changed = next != tag
        tag = next
        return changed
    }

    /// `_` read as `-`, spaces trimmed; nil for no choice. A BCP-47 language tag: 2 to 8 letters, then groups of 1 to 8
    /// letters or digits, at most 16 characters in all (what the server keeps).
    static func normalized(_ language: String?) throws -> String? {
        guard let language else { return nil }
        let tag = language.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-")
        if tag.isEmpty { return nil }
        let valid = tag.count <= 16
            && tag.range(of: "^[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8})*$", options: .regularExpression) != nil
        guard valid else {
            throw EspressoNotifyError.invalidArgument(
                "setLanguage: '\(language)' is not a language tag (a BCP-47 text of at most 16 characters, such as 'pt-BR')")
        }
        return tag
    }
}

// MARK: - TimeZoneState

/// The time zone the device sent last, safe to read from any task (`@unchecked Sendable`: one value, every access holds the lock).
final class TimeZoneState: @unchecked Sendable {
    private let lock = NSLock()
    private var zone: String?

    var value: String? {
        lock.lock(); defer { lock.unlock() }
        return zone
    }

    func set(_ next: String) {
        lock.lock(); defer { lock.unlock() }
        zone = next
    }
}
