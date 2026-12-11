// Public facade + EspressoConfig + supporting enums.
// EspressoRuntime holds the transport, the store and the device info.
// APNsProvider is wired into the runtime; requestPermission/getPermissionStatus/
//   handleDidRegister/handleDidFailToRegister are exposed on the EspressoNotify facade.
//
// baseURL is an init param (NOT a string-replace placeholder like the RN obfuscate.mjs).

import Foundation
import UserNotifications
// handleColdStart and the EspressoLaunchOptionsKey bridge below take real
// UIApplication.LaunchOptionsKey values, so UIKit has to be imported wherever it
// exists. Same guarded-import shape as APNsProvider, DeviceInfo, NotificationTier
// and EspressoStore: on macOS the guard drops it and the UIKit-only members go
// with it, on iOS both come in.
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Provider

/// Push token provider.  `.apns` is the iOS default; `.fcm` is provided via EspressoNotifyFCM.
public enum EspressoProvider: String, Sendable {
    /// The token comes straight from APNs (`didRegisterForRemoteNotificationsWithDeviceToken`).
    case apns
    /// The token is a Firebase Cloud Messaging registration token (package `EspressoNotifyFCM`).
    case fcm
}

// MARK: - EspressoNotifyLogLevel

/// How much the SDK writes to the unified log (`os.Logger`, subsystem `com.espressonotify.sdk`).
/// Messages never contain a push token, an external id or a payload.
public enum EspressoNotifyLogLevel: Int, Sendable {
    /// Nothing.
    case none    = 0
    /// Errors only (the default).
    case error   = 1
    /// Errors and warnings.
    case warn    = 2
    /// Plus a line for each major step (registered, identified, queue state).
    case info    = 3
    /// Everything, for debugging an integration.
    case verbose = 4
}

// MARK: - EspressoLogLevel

/// Crash-safety log level of the internal OS-callback logger. What the SDK writes to the
/// unified log is decided by `EspressoConfig.logLevel`, the one log level option.
public enum EspressoLogLevel: Sendable, Equatable {
    /// No logging.
    case none
    /// Log errors caught in do/catch blocks.
    case error
    /// Verbose debug output (includes .error messages).
    case debug
}

// MARK: - EspressoLogger

/// Internal entry point for the OS-callback entrypoints. It forwards to `EspressoLog`
/// (os.Logger, honoring `logLevel`); the message must NOT contain secrets/tokens.
struct EspressoLogger: Sendable {
    static func log(_ level: EspressoLogLevel, _ msg: String) {
        switch level {
        case .none:  break
        case .error: EspressoLog.error(msg)
        case .debug: EspressoLog.verbose(msg)
        }
    }
}

// MARK: - EspressoConfig

/// Immutable, `Sendable` configuration passed to `EspressoNotify.initialize(_:)`.
/// `baseURL` defaults to the production endpoint and can be overridden for staging/testing.
public struct EspressoConfig: Sendable {
    /// The project's public key (`pk_...`) from the dashboard. A secret key (`sk_...`) is refused.
    public let projectId: String
    /// The API address. Defaults to the production endpoint. It must be `https`; plain `http` is
    /// accepted in a debug build only.
    public let baseURL: URL
    /// Report `app_opened` and push permission changes without app code (default `true`): one
    /// `app_opened` each time the app comes to the foreground (the server uses it to credit an
    /// influenced open), and a `permission` lifecycle event when the user changes the permission,
    /// also in Settings while the app was closed. Nothing is reported, or kept, while consent is
    /// missing or the SDK is disabled. With `false` the app can call `trackAppOpened()` and
    /// `recordPermissionLifecycle(currentStatus:)` itself.
    public let autoTrack: Bool
    /// Which provider issues your push tokens. `.apns` (default) registers the APNs token; `.fcm`
    /// leaves the APNs token to Firebase and registers the FCM token the bridge hands over.
    public let provider: EspressoProvider
    /// When `true` the SDK sends and stores nothing until `EspressoNotify.setConsentGiven(true)`.
    public let requireConsent: Bool
    /// What the SDK writes to the unified log (os.Logger, subsystem `com.espressonotify.sdk`).
    /// Default `.error`. Messages never contain a push token, an external id or a payload.
    public let logLevel: EspressoNotifyLogLevel
    /// The App Group shared with your Notification Service Extension. Needed for the extension to
    /// report `received`, show images and sign requests; leave `nil` without an extension.
    public let appGroupId: String?
    /// Called with errors the SDK cannot throw (a failed background registration, a refused
    /// event). Optional; it may run on any thread.
    public let onError: (@Sendable (Error) -> Void)?

    /// Gives the SDK a new identity token when the server says the one it holds expired.
    /// The SDK calls it with the external id of the user and expects the signed token (a JWT, ES256)
    /// your server mints for that user. It is called once for a call that got 401
    /// `identity_token_expired`, and the call is sent again once with the result; calls of one user
    /// that expire together share one provider call. Without it, or when it throws or returns an
    /// empty string, the error of the call reaches your app. Leave `nil` when the project does not
    /// verify identity.
    public let identityTokenProvider: (@Sendable (String) async throws -> String)?

    /// When `true`, the SDK runs ``EspressoNotify/attest()`` on its own once after a registration succeeded,
    /// without delaying it: `devices.register` returns first. It runs only while the SDK may talk to the
    /// server (not disabled, consent given when required) and once per device id in a process; a failure never
    /// throws, it logs one warning with the fixed text `attestation_failed` and the next registration tries
    /// again. It needs ``signingEnabled``. Default `false`: attestation stays a manual call. A project in
    /// Enforce mode needs `true`.
    public let attestAfterRegister: Bool

    /// For SDKs that wrap this one (the Flutter plugin passes `"flutter"`); an app never sets it. It names the
    /// wrapper in the `sdk` field of the registration, so the server knows which SDK registered the token.
    /// `nil` (default) keeps `ios-native`; a value this SDK does not know is ignored and logged once.
    public let wrapperSdk: String?

    /// TLS certificate pinning — base64 SPKI-SHA256 hashes (raw, no "sha256/" prefix).
    ///
    /// Cross-platform format: the same pin list can be used for both iOS (this field) and
    /// Android (`EspressoConfig.pins`). Android prepends "sha256/" internally for OkHttp;
    /// iOS uses the raw base64 directly.
    ///
    /// - For production: include ≥2 pins (leaf + backup) to allow safe cert rotation.
    ///   Add the NEXT cert's SPKI hash as a backup pin BEFORE rotating the cert on the server.
    /// - Empty (default): pinning OFF — all connections use the OS default trust store.
    ///
    /// Example:
    /// ```swift
    /// EspressoConfig(
    ///     projectId: "pk_...",
    ///     pins: [
    ///         "AAABBB...base64...",  // current leaf/intermediate SPKI-SHA256
    ///         "XXXYYY...base64...",  // backup pin (rotation safety)
    ///     ]
    /// )
    /// ```
    public let pins: [String]

    /// When `true`, the SDK sends nothing while no pin is configured: a request
    /// fails with `EspressoNotifyError.pinningNotActive` before it reaches the network, so an app that
    /// asked for pinning never runs without it by mistake. Default `false` (React Native parity).
    /// A pin matches when the SPKI hash of any certificate of the validated chain is in `pins`.
    public let requirePinning: Bool

    /// When `true`, TLS pinning also applies to any subdomain of
    /// `baseURL.host` (e.g. `foo.api.espressonotify.com` is pinned when the host is
    /// `api.espressonotify.com`). Defaults to `false`. Has no effect when `pins` is empty.
    public let includeSubdomains: Bool

    /// When `true`, outgoing requests are signed with an ECDSA P-256 key
    /// stored in the Secure Enclave (or a software fallback on simulator/macOS).
    /// Signing adds X-KM-Device-Id / X-KM-Timestamp / X-KM-Nonce / X-KM-Signature /
    /// X-KM-Sig-Alg headers to all non-exempt requests.
    /// Exempt: /v1/attest/*. The register is signed with the key it sends as `signing_public_key`;
    /// it alone goes unsigned when no signature can be made.
    public let signingEnabled: Bool

    /// When `true`, a tap on a notification (not on one of its action
    /// buttons) opens the `url` of the push, after your `onNotificationOpened` handlers ran, but
    /// only when the link's scheme and host are in `deepLinkAllowList`. With it off, nothing is
    /// opened and your handler still receives the `url`. Default `false`.
    public let handleDeepLinks: Bool

    /// Where `handleDeepLinks` may send the app. Each entry is a scheme (`"myapp://"` or
    /// `"myapp:"`), which allows every link of that scheme, or a scheme and host
    /// (`"https://shop.example.com"`, `"myapp://offers"`; a host and an optional port, no path, no
    /// wildcard), which allows that host only. `"https://"` alone allows every HTTPS link; name a
    /// host instead. An entry of another shape is ignored, and a link that matches no entry is
    /// not opened. A link is never opened when its scheme is `javascript`, `data`, `file`,
    /// `vbscript`, `blob`, `about`, `intent` or `content`, however the list reads. Default: empty,
    /// so nothing opens.
    public let deepLinkAllowList: [String]

    /// How a notification that arrives while the app is in the foreground is
    /// presented. Default `[.banner, .list, .badge, .sound]`; pass `[]` to show nothing.
    public let foregroundPresentationOptions: UNNotificationPresentationOptions

    /// When `true` (the default), the SDK sets the app icon badge to 0 whenever the app becomes
    /// active and whenever the user opens a notification of Espresso Notify. Pass `false` to keep the
    /// badge for your own counting.
    public let clearBadgeOnOpen: Bool

    /// When `true`, the SDK also removes, on the same two moments, the delivered notifications
    /// that carry an Espresso Notify notification id. Notifications of your own app are never removed.
    /// Default `false`.
    public let clearNotificationsOnOpen: Bool

    /// Creates a configuration. Only `projectId` is required; every other option has the default
    /// documented on its property.
    public init(
        projectId: String,
        baseURL: URL = URL(string: "https://api.espressonotify.com")!,
        autoTrack: Bool = true,
        provider: EspressoProvider = .apns,
        requireConsent: Bool = false,
        logLevel: EspressoNotifyLogLevel = .error,
        appGroupId: String? = nil,
        pins: [String] = [],
        requirePinning: Bool = false,
        includeSubdomains: Bool = false,
        signingEnabled: Bool = false,
        handleDeepLinks: Bool = false,
        deepLinkAllowList: [String] = [],
        foregroundPresentationOptions: UNNotificationPresentationOptions = [.banner, .list, .badge, .sound],
        clearBadgeOnOpen: Bool = true,
        clearNotificationsOnOpen: Bool = false,
        onError: (@Sendable (Error) -> Void)? = nil,
        identityTokenProvider: (@Sendable (String) async throws -> String)? = nil,
        attestAfterRegister: Bool = false,
        wrapperSdk: String? = nil
    ) {
        self.projectId         = projectId
        self.baseURL           = baseURL
        self.autoTrack         = autoTrack
        self.provider          = provider
        self.requireConsent    = requireConsent
        self.logLevel          = logLevel
        self.appGroupId        = appGroupId
        self.pins              = pins
        self.requirePinning    = requirePinning
        self.includeSubdomains = includeSubdomains
        self.signingEnabled    = signingEnabled
        self.handleDeepLinks   = handleDeepLinks
        self.deepLinkAllowList = deepLinkAllowList
        self.foregroundPresentationOptions = foregroundPresentationOptions
        self.clearBadgeOnOpen  = clearBadgeOnOpen
        self.clearNotificationsOnOpen = clearNotificationsOnOpen
        self.onError           = onError
        self.identityTokenProvider = identityTokenProvider
        self.attestAfterRegister = attestAfterRegister
        self.wrapperSdk = wrapperSdk
    }
}

// MARK: - EspressoRuntime

/// Internal runtime holder.
///
/// Transport, store, and deviceInfo are wired here so that
/// the shared `EspressoNotifyDevices` has everything it needs.
/// The KeychainStore (with the App Group access group) persists pushToken/
/// signing_secret/projectId/identity so the NSE can read them.
///
/// `@unchecked Sendable` is justified because:
///  - `config` is `Sendable`.
///  - `transport` is `EspressoTransporting: Sendable`.
///  - `store` is an `actor` (inherently `Sendable`).
///  - `deviceInfo` is a `struct: Sendable`.
///  - `keychainStore` is `@unchecked Sendable` (immutable after init, SecItem thread-safe).
/// The only non-Sendable piece is `onError` in config, which is already declared
/// `@Sendable` in `EspressoConfig`. No mutable fields are added here beyond the
/// actor-protected `store`.
internal final class EspressoRuntime: @unchecked Sendable {
    let config: EspressoConfig
    let transport: EspressoTransport
    let store: EspressoStore
    let deviceInfo: DeviceInfo
    /// Keychain-backed secure store for pushToken/projectId/identity/signing_secret.
    /// Built with kSecAttrAccessGroup = appGroupId (when set) so the NSE process can read tokens.
    let keychainStore: KeychainStore
    /// Renews an expired identity token once for every call that carries it: register, identify,
    /// the erasure and the preferences. Shared so calls of one user that expire together
    /// share one provider call.
    let identityTokens: IdentityTokenRenewal
    /// The one `EspressoNotifyDevices` the SDK hands out: `EspressoNotify.devices` returns this instance,
    /// and the APNs provider and the token-refresh observer register through it too.
    let devices: EspressoNotifyDevices
    /// APNs authorization + token registration provider.
    let apnsProvider: APNsProvider
    /// Token-refresh observer implementing explicit-replace on rotation.
    let tokenRefreshObserver: TokenRefreshObserver
    /// Applies a consent change and registers the token that waited for it.
    let consent: ConsentCoordinator
    /// UNUserNotificationCenterDelegate adapter (willPresent/didReceive,
    /// cold-start grouping). `@unchecked Sendable` self-contained — see its own header.
    let notificationDelegate: EspressoNotificationDelegate

    /// The app's tap handlers and the allow-listed deep link.
    let openDispatcher: NotificationOpenDispatcher

    /// Categories registrar — fetches, maps, and registers
    /// `UNNotificationCategory` / `UNNotificationAction` from the backend.
    let categoryRegistrar: CategoryRegistrar

    /// Shared `EventTracker` instance — stored on the runtime so that its
    /// `_sessionFlag` (app_opened session debounce) is shared across all call sites.
    /// Creating a new `EventTracker` per call would reset the flag, breaking the debounce.
    let eventTracker: EventTracker

    /// Shared `LifecycleTracker` instance — records permission/identity/
    /// subscription transitions to POST /v1/devices/lifecycle.
    /// Stored on the runtime so that `_lastPermissionStatus` (AtomicBox) is shared across
    /// all call sites — permission tracking state belongs to the SDK lifecycle, not any
    /// individual `LifecycleTracker` copy.
    let lifecycleTracker: LifecycleTracker

    /// ECDSA P-256 request signer (nil when config.signingEnabled = false).
    /// Stored so that `EspressoNotifyDevices.init(runtime:)` can pass it to `EspressoNotifyDevices.register()` for
    /// including `signing_public_key` in the register body.
    /// The signer is also wired into `transport.requestSigner` via `SigningTransportWrapper`
    /// so ALL non-exempt requests include X-KM-* headers.
    let signer: SecureEnclaveRequestSigner?

    /// Reports `app_opened` and permission changes (`nil` when `autoTrack` is off).
    let autoTracker: AutoTracker?

    /// Sends the time zone again once per change of the device (after the consent and disabled checks).
    private(set) var timeZoneWatcher: TimeZoneWatcher?

    /// The App Attest chain behind `EspressoNotify.attest()`.
    let appAttest: AppAttestProvider

    init(
        config: EspressoConfig,
        keychainBackend: any KeychainBackend = SystemKeychainBackend(),
        sessionConfiguration: URLSessionConfiguration? = nil,
        appAttestService: (any AppAttestServicing)? = nil,
        signingKeyStore: SigningKeyStore? = nil
    ) throws {
        self.config = config
        EspressoLog.level = config.logLevel

        // Transport validates the projectId at init (throws on sk_/empty projectId).
        //
        // If config.pins is non-empty, build a PinningDelegate and inject it
        // as the URLSession delegate so all HTTP(S) connections from this transport are pinned.
        // The delegate is lightweight (immutable after init) and safe for concurrent use.
        // EspressoPinning.makeDelegate NEVER throws — bad config falls back to nil (default-trust).
        let pinningDelegate: (any URLSessionDelegate)? = EspressoPinning.makeDelegate(
            pins: config.pins,
            host: config.baseURL.host ?? "api.espressonotify.com",
            includeSubdomains: config.includeSubdomains
        )
        // Plain http is refused outside a debug build; checked before any global state.
        try TransportPolicy.validate(baseURL: config.baseURL)
        if config.requirePinning && config.pins.isEmpty {
            EspressoLog.error("requirePinning is on and no pin is configured: every request will be refused. Pass the SPKI pins in EspressoConfig.pins.")
        }

        // Build the transport first: an invalid project key throws here, before any global
        // state (pinning, App Group defaults) is touched, so a failed initialize leaves no trace.
        let transport: EspressoTransport
        if let sessionConfiguration {
            // Unit-test seam: a session whose requests a test answers (no real network).
            transport = try EspressoTransport(config: config, sessionConfiguration: sessionConfiguration,
                                              sessionDelegate: pinningDelegate)
        } else {
            transport = try EspressoTransport(config: config, sessionDelegate: pinningDelegate)
        }

        // Update the global EspressoPinning state to match the config.
        if config.pins.isEmpty {
            EspressoPinning.disablePinning()
        } else {
            EspressoPinning.enableEspressoPinning(
                pins: config.pins,
                host: config.baseURL.host ?? "api.espressonotify.com"
            )
        }
        self.transport = transport

        // Build the Keychain store with App Group access-group so the NSE process
        // (separate address space) can read pushToken/signing_secret.
        // The production service "com.espressonotify.sdk" is shared with DeviceInfoKeychain so
        // device_id written by one is readable by the other.
        // Also used below to pass to EspressoStore.init for consent restoration.
        let builtKeychainStore = KeychainStore(
            service: "com.espressonotify.sdk",
            accessGroup: config.appGroupId,
            userDefaultsSuiteName: config.appGroupId,  // non-secret flags in shared UserDefaults
            backend: keychainBackend
        )
        self.keychainStore = builtKeychainStore

        // The Notification Service Extension has no config of its own. Leave it the
        // two non-secret flags it needs to send no `received` event before consent is given.
        builtKeychainStore.setBool(config.requireConsent, forFlag: KeychainStore.Flags.requireConsent)
        if config.requireConsent {
            builtKeychainStore.setBool(builtKeychainStore.string(forKey: KeychainStore.Keys.consentGiven) == "1",
                                       forFlag: KeychainStore.Flags.consentGiven)
        }

        // The opt-out of an earlier launch: leave the extension its copy.
        builtKeychainStore.setSharedFlag(builtKeychainStore.string(forKey: KeychainStore.Keys.sdkDisabled) == "1",
                                         forFlag: KeychainStore.Flags.sdkDisabled)

        // Write non-secret config to App Group UserDefaults so the NSE can read
        // projectId and baseURL when building the track POST (NSEReceivedReporter).
        // CA92.1 declared in PrivacyInfo.xcprivacy.
        if let groupId = config.appGroupId, let defaults = UserDefaults(suiteName: groupId) {
            defaults.set(config.projectId, forKey: "espresso.projectId")
            defaults.set(config.baseURL.absoluteString, forKey: "espresso.baseURL")
            // The extension sends nothing while the app requires pinning and has no pin.
            defaults.set(config.requirePinning, forKey: "espresso.requirePinning")
        }

        // Without an App Group the extension cannot report `received`; say it once.
        if (config.appGroupId ?? "").isEmpty { AppGroupMissingWarning.warnOnce() }

        // A switch of user the last run did not finish signs the user out, before the store restores one.
        EspressoNotifyDevices.signOutInterruptedSwitch(keychain: builtKeychainStore)

        // Build store — use App Group container if appGroupId is set (NSE sharing).
        // Write pins + pinnedHost to App Group UserDefaults so the NSE process
        // (which runs in a separate address space) can read them to build its own pinned URLSession.
        // Keys "espresso.pins" and "espresso.pinnedHost" are non-secret (public SPKI hashes) so
        // UserDefaults (suiteName:) storage is appropriate here.
        if let groupId = config.appGroupId, !config.pins.isEmpty,
           let defaults = UserDefaults(suiteName: groupId) {
            defaults.set(config.pins, forKey: "espresso.pins")
            defaults.set(config.baseURL.host ?? "api.espressonotify.com", forKey: "espresso.pinnedHost")
        }
        let container: URL
        if let groupId = config.appGroupId,
           let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId) {
            container = groupURL
        } else {
            container = (try? FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )) ?? FileManager.default.temporaryDirectory
        }
        // Collect device info (IDFV device_id, app/os version, timezone, locale).
        // The production Keychain service is "com.espressonotify.sdk".
        // DeviceInfo is built BEFORE the store so we can pass deviceId directly to EspressoStore.init
        // (store.deviceId used to be nil at runtime because setDeviceId was never called).
        //
        // Pass config.appGroupId as the accessGroup so device_id
        // lands in the SAME shared App Group Keychain as KeychainStore (built above with the same
        // service + accessGroup). Without this, device_id was written into the app-only Keychain
        // even when an App Group was configured, making it unreadable by the NSE process — silently
        // breaking the NSE's reading of device_id to sign trackReceived.
        // While consent is required and missing the SDK keeps nothing but the flag, so
        // the device id is not written to the Keychain yet (`ConsentCoordinator` writes it when
        // consent is given).
        let consentMissing = config.requireConsent
            && builtKeychainStore.string(forKey: KeychainStore.Keys.consentGiven) != "1"
        self.deviceInfo = DeviceInfo.current(
            overrides: .init(),
            keychain: DeviceInfoKeychain(
                service: "com.espressonotify.sdk",
                accessGroup: config.appGroupId,
                backend: keychainBackend
            ),
            persist: !consentMissing,
            // A stored device id with no signing key makes a new id before the first signed register.
            signingKey: config.signingEnabled
                ? { SecureEnclaveRequestSigner(accessGroup: config.appGroupId, keyStore: signingKeyStore).keyPresence() }
                : nil
        )

        // Pass deviceId at store construction time (synchronous) so future callers
        // (forgetDevice, any code reading store.deviceId) get the correct value immediately.
        // Pass requireConsent and builtKeychainStore so the store restores prior consent.
        self.store = EspressoStore(
            transport: transport,
            container: container,
            onError: config.onError,
            deviceId: deviceInfo.deviceId,
            requireConsent: config.requireConsent,
            keychainStore: builtKeychainStore,
            batchesTrackEvents: true,
            spreadWindow: TrackBatch.spreadWindow,
            // The queue holds push tokens and user ids: sealed on disk with a Keychain key.
            queueCipher: KeychainQueueCipher(keychain: builtKeychainStore)
        )

        // Wire ECDSA request signing when config.signingEnabled = true.
        //
        // SigningTransportWrapper.init sets transport.requestSigner so ALL subsequent
        // send() / sendDecodable() calls (including EspressoStore queue flush) inject
        // X-KM-* headers on non-exempt paths.  The signer is also stored on the runtime
        // so EspressoNotifyDevices.init(runtime:) can pass it to register() for signing_public_key.
        //
        // deviceInfo.deviceId is used directly (synchronous) rather than awaiting the actor
        // store — both values come from the same DeviceInfo source of truth.
        if config.signingEnabled {
            // The key lives in the App Group's Keychain group, so the Notification Service Extension
            // can sign its `received` request with it.
            let builtSigner = SecureEnclaveRequestSigner(deviceId: deviceInfo.deviceId ?? "",
                                                          accessGroup: config.appGroupId,
                                                          keyStore: signingKeyStore)
            _ = SigningTransportWrapper(base: transport, signer: builtSigner)
            self.signer = builtSigner
        } else {
            self.signer = nil
        }

        // Build APNsProvider wired to the live
        // UNUserNotificationCenter and UIApplication (iOS) or stub implementations (macOS/test).
        // Uses #if canImport(UIKit) so swift build on macOS doesn't import UIKit.
        // lifecycleTracker is built below and set on devicesInstance retroactively via
        // a separate EspressoNotifyDevices construction in init(runtime:). At this point we pass nil and let
        // the runtime init(runtime:) path inject it after lifecycleTracker is created.
        // Actually, we build the lifecycle tracker first (it only needs the store), then pass it.
        let earlyLifecycleTracker = LifecycleTracker(store: store)

        let renewal = IdentityTokenRenewal.make(
            provider: config.identityTokenProvider, store: store, keychainStore: builtKeychainStore)
        self.identityTokens = renewal
        if let wrapper = config.wrapperSdk, !EspressoNotifyDevices.wrapperMarkers.contains(wrapper) {
            EspressoLog.warn("wrapperSdk is not a wrapper this SDK knows, so the registration keeps the ios-native marker")
        }
        let devicesInstance = EspressoNotifyDevices(
            transport: transport,
            store: store,
            deviceInfo: deviceInfo,
            provider: config.provider,
            lifecycleTracker: earlyLifecycleTracker,
            keychainStore: keychainStore,
            signer: signer,
            retry: .standard,
            identityTokens: renewal,
            sdkMarker: EspressoNotifyDevices.markerFor(wrapper: config.wrapperSdk)
        )
        self.devices = devicesInstance
        // A marked token is released once per process, when the SDK may talk to the server.
        devicesInstance.attemptUnlinkAtStartUp()
        // With the opt-in, a successful registration is followed by one attestation (see `AfterRegisterAttestation`).
        if config.attestAfterRegister { devicesInstance.afterRegisterAttestation.enable { try await EspressoNotify.attest() } }

        // Build the token-refresh observer (explicit-replace strategy).
        // Wire onError so that register/unregister failures surface to the host app.
        let observer = TokenRefreshObserver(
            devices: devicesInstance,
            store: store,
            deviceId: deviceInfo.deviceId,
            onError: config.onError
        )
        self.tokenRefreshObserver = observer
        self.consent = ConsentCoordinator(store: store, keychainStore: builtKeychainStore,
                                          tokenRefreshObserver: observer)

        #if canImport(UIKit)
        self.apnsProvider = APNsProvider(
            center: LiveNotificationCenter.shared,
            application: LiveApplication.shared,
            devices: devicesInstance,
            onError: config.onError,
            tokenRefreshObserver: observer
        )
        #else
        // macOS / Swift Package test host: no UIKit.
        // APNsProvider is still constructable via the protocol seam; the live
        // UIKit implementations are unavailable, so we use a no-op stub.
        // Real authorization/registration is only meaningful on iOS device/simulator.
        self.apnsProvider = APNsProvider(
            center: NoOpNotificationCenter(),
            application: NoOpApplication(),
            devices: devicesInstance,
            onError: config.onError,
            tokenRefreshObserver: observer
        )
        #endif

        // Build the shared EventTracker once and store it
        // on the runtime. This ensures the `_sessionFlag` (app_opened session debounce) is
        // shared across all call sites — the notification delegate adapter and the
        // `EspressoNotify.trackAppOpened()` facade use the SAME instance.
        let sharedTracker = EventTracker(store: self.store)
        self.eventTracker = sharedTracker

        // Reuse the early lifecycle tracker built above (the same instance
        // was already injected into devicesInstance, so identify/unregister use it automatically).
        // _lastPermissionStatus (AtomicBox) is shared across all call sites via the same instance.
        self.lifecycleTracker = earlyLifecycleTracker

        self.appAttest = AppAttestProvider(
            service: appAttestService ?? LiveAppAttestService(), transport: transport, keychain: builtKeychainStore,
            signingKey: self.signer)

        // The time zone follows the device; one registration per change, debounced.
        let timeZoneWatcher = TimeZoneWatcher { [devicesInstance] zone in await devicesInstance.timeZoneDidChange(to: zone) }
        timeZoneWatcher.start()
        self.timeZoneWatcher = timeZoneWatcher

        // app_opened and permission changes without app code.
        if config.autoTrack {
            let provider = self.apnsProvider
            let tracker = AutoTracker(
                eventTracker: sharedTracker, lifecycleTracker: earlyLifecycleTracker, store: store,
                keychain: builtKeychainStore, permission: { await provider.getPermissionStatus() })
            tracker.start()
            self.autoTracker = tracker
        } else {
            self.autoTracker = nil
        }

        // UNUserNotificationCenterDelegate adapter wired with the shared
        // EventTracker. trackOpen/trackClick/trackDismissed/trackAppOpened enqueue to the
        // offline queue and POST /v1/notifications/track (SILENT, best-effort, 204,
        // idempotent on (notification_id, push_token, event)).
        let dispatcher = NotificationOpenDispatcher(
            handleDeepLinks: config.handleDeepLinks,
            allowList: config.deepLinkAllowList
        )
        self.openDispatcher = dispatcher
        self.notificationDelegate = EspressoNotificationDelegate(
            eventSink: sharedTracker,
            opening: dispatcher,
            foregroundOptions: config.foregroundPresentationOptions,
            foregroundHook: .shared,
            badgeOnOpen: BadgeOnOpen(
                clearBadge: config.clearBadgeOnOpen, clearNotifications: config.clearNotificationsOnOpen,
                appGroupId: config.appGroupId),
            onError: config.onError,
            appGroupId: config.appGroupId
        )
        // The badge (and, with the flag, the delivered notifications) clear when the app becomes active.
        let badgeOnOpen = self.notificationDelegate.badgeOnOpen
        activeObserver.withLock {
            $0 = NotificationCenter.default.addObserver(
                forName: AutoTracker.didBecomeActive, object: nil, queue: nil
            ) { _ in badgeOnOpen.clear() }
        }

        // Categories registrar.
        // Uses EspressoTransport (which conforms to EspressoTransportingWithBody) to decode
        // the GET /v1/notifications/categories response array.
        // LiveCategoryCenter wraps the process-wide UNUserNotificationCenter.
        // store (EspressoStore) conforms to CategoryStoring via extension in CategoryRegistrar.swift.
        let registrar = CategoryRegistrar(
            transport: transport,
            center: LiveCategoryCenter.shared,
            store: store,
            onError: config.onError
        )
        self.categoryRegistrar = registrar

        // Cold-start offline re-registration: load espresso_categories.json from the
        // local cache and call setNotificationCategories immediately so categories are always
        // registered on the system, even when this launch is offline.
        // Crash-safety: reRegisterCachedCategories() is SILENT — it never throws.
        // The Task captures `registrar` strongly; it is safe because CategoryRegistrar is a
        // value type (struct) and EspressoRuntime outlives any individual task it spawns.
        let categoriesTask = Task {
            await registrar.reRegisterCachedCategories()
        }

        // Start the replay triggers (network back, app in the foreground) and
        // send what an earlier run left in the offline queue. `start()` was never called before,
        // so a queued event waited for an unrelated enqueue.
        let launchedStore = store
        let launchTask = Task {
            await launchedStore.launch()
        }
        initTasks.withLock { $0 = [categoriesTask, launchTask] }
    }

    /// The tasks `init` started, kept so `destroy()` can cancel them.
    private let initTasks = LockedValue<[Task<Void, Never>]>([])

    /// The observer that clears the badge when the app becomes active.
    private let activeObserver = LockedValue<NSObjectProtocol?>(nil)

    /// `destroy()` steps 1, 3, 4 and 5 for this runtime: everything that is synchronous.
    func teardown() {
        autoTracker?.stop()
        timeZoneWatcher?.stop()
        initTasks.withLock { tasks in
            tasks.forEach { $0.cancel() }
            tasks = []
        }
        let observer = activeObserver.withLock { (slot: inout NSObjectProtocol?) -> NSObjectProtocol? in
            defer { slot = nil }
            return slot
        }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        notificationDelegate.teardown()
        openDispatcher.clear()
    }
}

/// A value behind a lock, for the few fields a runtime mutates after `init`.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

// MARK: - macOS no-op stubs (test host / macOS builds)

#if !canImport(UIKit)
/// No-op center used on macOS where UNUserNotificationCenter authorization dialogs are unavailable.
private struct NoOpNotificationCenter: NotificationAuthorizationProviding {
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool { false }
    func authorizationStatus() async -> UNAuthorizationStatus { .notDetermined }
}

/// No-op application stub used on macOS.
private struct NoOpApplication: ApplicationRegistering {
    @MainActor func registerForRemoteNotifications() {}
}
#endif

// MARK: - Espresso (public façade)

/// Entry-point namespace for the Espresso SDK.
///
/// Usage:
/// ```swift
/// EspressoNotify.initialize(EspressoConfig(projectId: "pk_..."))
/// try await EspressoNotify.requestPermission()
/// ```
public enum EspressoNotify {
    // Stored with nonisolated(unsafe) because mutation is protected by the
    // guard-once pattern in initialize(_:).
    nonisolated(unsafe) internal static var runtime: EspressoRuntime?

    /// Backing storage for `swizzleEnabled`.
    nonisolated(unsafe) private static var _swizzleEnabled = false

    /// The SDK version, also sent on every request as `X-Espresso-SDK: ios/<version>`.
    public static let version = "0.1.0"

    /// Value of the `X-Espresso-SDK` request header.
    internal static let sdkHeaderValue = "ios/\(version)"

    /// Initialize the SDK.  Must be called once (idempotent; subsequent calls are no-ops).
    ///
    /// - Throws: `EspressoNotifyError.invalidProjectId` when the project key is empty or a
    ///   secret key (`sk_`). The SDK is left uninitialized and the host app keeps running.
    public static func initialize(_ config: EspressoConfig) throws {
        try initialize(config, keychainBackend: SystemKeychainBackend())
    }

    /// Unit-test seam: same as `initialize(_:)` with the keychain backend chosen by the
    /// caller, so tests run without touching the developer's login keychain.
    internal static func initialize(
        _ config: EspressoConfig,
        keychainBackend: any KeychainBackend,
        sessionConfiguration: URLSessionConfiguration? = nil,
        appAttestService: (any AppAttestServicing)? = nil,
        signingKeyStore: SigningKeyStore? = nil
    ) throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard runtime == nil else { return }
        runtime = try EspressoRuntime(config: config, keychainBackend: keychainBackend,
                                      sessionConfiguration: sessionConfiguration,
                                      appAttestService: appAttestService, signingKeyStore: signingKeyStore)
    }

    /// Serializes `initialize` and `destroy`, because `runtime` is plain static storage.
    private static let lifecycleLock = NSLock()

    /// Hooks `destroy()` calls once, in order, after the SDK's own teardown. An add-on that owns
    /// state the core cannot see (the FCM bridge holds the `Messaging` delegate) registers here.
    private static let teardownHooks = LockedValue<[@Sendable () -> Void]>([])

    /// SPI for the add-on libraries: run `hook` once on the next `destroy()`.
    @_spi(Teardown)
    public static func registerTeardown(_ hook: @escaping @Sendable () -> Void) {
        teardownHooks.withLock { $0.append(hook) }
    }

    /// Tear the SDK down: stops the automatic tracking, hands the queued events off one last time,
    /// stops the replay triggers, cancels the start-up work, gives back the notification center's
    /// delegate when it is still the SDK's own (one the host set stays), drops the tap handlers,
    /// resets the pinning status and runs the teardown hooks. A later ``initialize(_:)`` starts
    /// again from scratch. Calling it when the SDK is not initialized, or twice, does nothing.
    public static func destroy() async {
        let torn: EspressoRuntime? = {
            lifecycleLock.lock()
            defer { lifecycleLock.unlock() }
            guard let current = runtime else { return nil }
            current.teardown()
            swizzleEnabled = false
            EspressoPinning.disablePinning()
            let hooks = teardownHooks.withLock { hooks -> [@Sendable () -> Void] in
                defer { hooks = [] }
                return hooks
            }
            hooks.forEach { $0() }
            runtime = nil
            return current
        }()
        // The hand-off awaits the network, so it runs outside the lock; it uses the old store.
        await torn?.store.stop()
    }

    /// Access the device-management facade (the same instance on every access).
    ///
    /// - Throws: `EspressoNotifyError.notInitialized` before `initialize(_:)` succeeded.
    public static var devices: EspressoNotifyDevices {
        get throws { try requireRuntime().devices }
    }

    /// The APNs authorization + registration provider.
    /// Throws `EspressoNotifyError.notInitialized` before `initialize(_:)` succeeded.
    internal static var apns: APNsProvider {
        get throws { try requireRuntime().apnsProvider }
    }

    internal static func requireRuntime() throws -> EspressoRuntime {
        guard let r = runtime else {
            throw EspressoNotifyError.notInitialized
        }
        return r
    }

    /// Report an error to the SDK's `onError` handler.
    ///
    /// Used by modules outside of EspressoNotify (e.g. EspressoNotifyFCM) to route
    /// errors through the configured error handler without needing to access the internal runtime.
    /// No-op when the SDK is not initialized or no `onError` was configured.
    public static func reportError(_ error: Error) {
        runtime?.config.onError?(error)
    }

    /// Whether the SDK has been initialized (i.e. `EspressoNotify.initialize(_:)` has been called).
    ///
    /// Used by EspressoNotifyFCM to check initialization before accessing `EspressoNotify.devices`.
    public static var isInitialized: Bool { runtime != nil }
}

// MARK: - Espresso APNs convenience API

extension EspressoNotify {

    /// Request push notification authorization and register for remote notifications.
    ///
    /// Convenience wrapper around `EspressoNotify.apns.requestPermission(options:)`.
    ///
    /// Call from `application(_:didFinishLaunchingWithOptions:)` or SwiftUI `.onAppear`.
    /// The system will call `didRegisterForRemoteNotificationsWithDeviceToken` asynchronously
    /// with the token; forward it to `EspressoNotify.handleDidRegister(deviceToken:)`.
    ///
    /// - Parameter options: Authorization options. Default: `[.alert, .badge, .sound]`.
    /// - Returns: The resulting `EspressoNotifyPermissionStatus`.
    /// - Throws: Any error from the underlying `requestAuthorization` call.
    @discardableResult
    public static func requestPermission(
        options: UNAuthorizationOptions = [.alert, .badge, .sound]
    ) async throws -> EspressoNotifyPermissionStatus {
        try await apns.requestPermission(options: options)
    }

    /// Ask for provisional authorization and register for remote notifications. The system shows no
    /// prompt: notifications arrive quietly in Notification Center until the user keeps or turns off
    /// the delivery.
    ///
    /// It asks for alerts, badges, sounds and `.provisional`. A provisional grant is a grant: the
    /// result is `.granted`, or `.denied` for a user who had already refused. As with
    /// ``requestPermission(options:)``, the system then hands the token to your app; forward it to
    /// ``handleDidRegister(deviceToken:)``, which registers the device. With `autoTrack` on, a change
    /// of the permission is reported right away, since no prompt (and so no new activation) follows;
    /// with it off, call ``recordPermissionLifecycle(currentStatus:)``.
    ///
    /// - Returns: The resulting `EspressoNotifyPermissionStatus`.
    /// - Throws: `EspressoNotifyError.notInitialized` before `initialize(_:)` succeeded, or any error
    ///   from the underlying `requestAuthorization` call.
    @discardableResult
    public static func requestProvisionalPermission() async throws -> EspressoNotifyPermissionStatus {
        let runtime = try requireRuntime()
        return try await requestProvisionalPermission(provider: runtime.apnsProvider, autoTracker: runtime.autoTracker)
    }

    /// Test seam: same as `requestProvisionalPermission()` with an injectable `provider` and `autoTracker`
    /// (`nil` is `autoTrack` off).
    @discardableResult
    static func requestProvisionalPermission(
        provider: APNsProvider, autoTracker: AutoTracker?
    ) async throws -> EspressoNotifyPermissionStatus {
        let before = await provider.getPermissionStatus()
        let status = try await provider.requestProvisionalPermission()
        await autoTracker?.permissionAsked(before: before, now: status)
        return status
    }

    /// Read the current push permission status without prompting the user.
    ///
    /// Convenience wrapper around `EspressoNotify.apns.getPermissionStatus()`.
    ///
    /// - Throws: `EspressoNotifyError.notInitialized` before `initialize(_:)` succeeded.
    public static func getPermissionStatus() async throws -> EspressoNotifyPermissionStatus {
        try await apns.getPermissionStatus()
    }

    /// Forward `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    ///
    /// Converts the raw `Data` token to lowercase hex and registers it with `provider:"apns"`.
    /// When `EspressoConfig.provider` is `.fcm` it registers nothing: the FCM token is what the
    /// backend needs (see `handlePushToken(_:provider:)`).
    /// This path is SILENT — errors go to `EspressoConfig.onError`, not thrown.
    ///
    /// Call from your `AppDelegate` (or `@UIApplicationDelegateAdaptor`):
    /// ```swift
    /// func application(_ application: UIApplication,
    ///                  didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    ///     Task { await EspressoNotify.handleDidRegister(deviceToken: deviceToken) }
    /// }
    /// ```
    public static func handleDidRegister(deviceToken: Data) async {
        await runtime?.apnsProvider.handleDidRegister(deviceToken: deviceToken)
    }

    /// Hand over a push token with the provider that issued it.
    ///
    /// For `EspressoNotifyFCM`, which calls it with the Firebase registration token and `.fcm`; an
    /// app that sends through APNs directly uses `handleDidRegister(deviceToken:)`. The token goes
    /// through the same logic as an APNs token: registered with its own provider, a rotation
    /// releases the old token and identifies the user again, nothing is sent without consent.
    ///
    /// With `EspressoConfig.provider == .fcm`, `handleDidRegister(deviceToken:)` registers nothing
    /// (the APNs token belongs to Firebase, which exchanges it for the FCM token).
    public static func handlePushToken(_ token: String, provider: EspressoProvider) async {
        guard let runtime, !token.isEmpty else { return }
        await runtime.tokenRefreshObserver.onToken(token, provider: provider)
    }

    /// Forward `application(_:didFailToRegisterForRemoteNotificationsWithError:)`.
    ///
    /// Forwards the error to `EspressoConfig.onError`. Never throws, never crashes.
    ///
    /// Call from your `AppDelegate`:
    /// ```swift
    /// func application(_ application: UIApplication,
    ///                  didFailToRegisterForRemoteNotificationsWithError error: Error) {
    ///     EspressoNotify.handleDidFailToRegister(error)
    /// }
    /// ```
    public static func handleDidFailToRegister(_ error: Error) {
        runtime?.apnsProvider.handleDidFailToRegister(error)
    }
}

// MARK: - Espresso categories facade

extension EspressoNotify {

    /// Fetch notification categories from the backend and register them on
    /// `UNUserNotificationCenter`.
    ///
    /// Call from `application(_:didFinishLaunchingWithOptions:)` (or SwiftUI `.task`)
    /// after `initialize(_:)`. Safe to call on every launch — the result is registered
    /// on the system and cached locally for offline re-registration.
    ///
    /// This method is **SILENT** (best-effort) — it never throws. Errors are reported
    /// to `EspressoConfig.onError`.
    ///
    /// Action taps on registered categories arrive in
    /// `userNotificationCenter(_:didReceive:withCompletionHandler:)` via the
    /// `EspressoNotificationDelegate`. Custom action identifiers are routed to
    /// `trackClick`.
    public static func registerCategories() async {
        await runtime?.categoryRegistrar.registerCategories()
    }
}

// MARK: - Espresso silent-push facade

extension EspressoNotify {

    /// Tell the SDK about a remote notification that reached the app in the background.
    ///
    /// Call it from `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` for every
    /// remote notification, silent (`content-available: 1`) or not:
    /// ```swift
    /// func application(_ application: UIApplication,
    ///                  didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    ///                  fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
    ///     if EspressoNotify.handleRemoteNotification(userInfo: userInfo) {
    ///         // a push of Espresso Notify; do your background work here
    ///     }
    ///     completionHandler(.newData)
    /// }
    /// ```
    ///
    /// The SDK **never reports `received` for a silent push**: Apple throttles them and the service
    /// extension does not run for them, so a count would be a guess. `received` is what the
    /// Notification Service Extension sees on a visible push. The SDK does not call your
    /// `fetchCompletionHandler`; you decide the result.
    ///
    /// A silent push (one with no `alert`) is also handed to the listeners of ``onSilentPush(_:)``.
    ///
    /// - Returns: `true` when the payload is a push of Espresso Notify (it carries a notification
    ///   id); `false` for any other push, or before `initialize(_:)` succeeded. Never throws.
    @discardableResult
    public static func handleRemoteNotification(userInfo: [AnyHashable: Any]) -> Bool {
        guard runtime != nil else { return false }
        guard SilentPushHandler.handle(userInfo: userInfo) else { return false }
        if let id = NotificationID.parse(from: userInfo), SilentPushHandler.isSilent(userInfo: userInfo) {
            SilentPushDispatcher.shared.dispatch(EspressoSilentPushEvent(
                notificationId: id, data: NotificationOpenDispatcher.customPayload(from: userInfo)))
        }
        return true
    }

    /// Register a listener for silent pushes.
    ///
    /// Called once for every silent push (a push with no `alert`) that reaches
    /// ``handleRemoteNotification(userInfo:)``, with the notification id and the custom keys of the
    /// push. The SDK posts nothing and reports no `received` for it.
    ///
    /// If the push wakes the app before a listener exists, the SDK keeps it in memory: at most 10
    /// silent pushes, for at most 60 seconds, handed in arrival order to the first listener that
    /// registers. When the queue is full the oldest is dropped, one that waited longer is never
    /// delivered, and a listener registered later gets none of them. A notification id is delivered
    /// once. Nothing is written to the device, so delivery is best effort.
    ///
    /// The listener runs on the thread that called `handleRemoteNotification`, inside the time the
    /// system allows for background work.
    ///
    /// - Returns: A subscription; call `cancel()` to stop the listener.
    @discardableResult
    public static func onSilentPush(
        _ listener: @escaping @Sendable (EspressoSilentPushEvent) -> Void
    ) -> EspressoNotifySubscription {
        SilentPushDispatcher.shared.add(listener)
    }

    /// Decide, push by push, how a visible push shows while the app is open.
    ///
    /// `hook` is called synchronously for each visible push that arrives in the foreground, before the system shows it, with
    /// the notification id, title, body and custom keys. The presentation it returns (banner, list, sound, badge) replaces
    /// ``EspressoConfig/foregroundPresentationOptions`` for that push; `nil` shows nothing. A hook that throws leaves the
    /// default in force and logs `foreground_hook_error` once. The hook changes how the push shows, not what the SDK
    /// reports. In the background the hook is not called.
    ///
    /// One hook at a time: a new call replaces the old one. Safe to call before `initialize(_:)`.
    ///
    /// - Returns: A subscription; call `cancel()` to remove the hook and restore the default.
    @discardableResult
    public static func onForegroundNotification(
        _ hook: @escaping @Sendable (EspressoForegroundNotification) throws -> EspressoForegroundPresentation?
    ) -> EspressoNotifySubscription {
        ForegroundHook.shared.set(hook)
    }
}

// MARK: - Espresso app-opened facade

extension EspressoNotify {

    /// Fire the influenced-open sentinel when the app comes to foreground.
    ///
    /// Emits `POST /v1/notifications/track` with
    /// `{notification_id:0, event:"app_opened", push_token}`.
    /// The backend correlates against recent sends to this
    /// `push_token` within the last 30 minutes — the client NEVER includes the window.
    ///
    /// **Session debounce**: call this from `applicationDidBecomeActive` (UIKit) or
    /// `.onChange(of: scenePhase) { if $0 == .active }` (SwiftUI). The SDK emits
    /// exactly one `app_opened` event per foreground session. Repeated calls within the
    /// same session (e.g., control-center dismissal, incoming-call return) are silently
    /// dropped. Call `resetAppOpenedSession()` from `applicationWillResignActive` /
    /// `sceneWillDeactivate` so the next foreground entry fires a fresh event.
    ///
    /// ```swift
    /// // UIKit AppDelegate:
    /// func applicationDidBecomeActive(_ application: UIApplication) {
    ///     EspressoNotify.trackAppOpened()
    /// }
    /// func applicationWillResignActive(_ application: UIApplication) {
    ///     EspressoNotify.resetAppOpenedSession()
    /// }
    ///
    /// // SwiftUI:
    /// .onChange(of: scenePhase) { phase in
    ///     if phase == .active   { EspressoNotify.trackAppOpened() }
    ///     if phase == .inactive { EspressoNotify.resetAppOpenedSession() }
    /// }
    /// ```
    ///
    /// SILENT — best-effort, never throws.
    public static func trackAppOpened() {
        runtime?.eventTracker.trackAppOpened()
    }

    /// Reset the per-session app_opened debounce.
    ///
    /// Call from `applicationWillResignActive` / `sceneWillDeactivate` so the NEXT
    /// foreground entry fires a fresh `app_opened` event.
    /// No-op if the SDK has not been initialized.
    public static func resetAppOpenedSession() {
        runtime?.eventTracker.resetAppOpenedSession()
    }
}

// MARK: - Espresso track-open / track-click facade

extension EspressoNotify {

    /// Enqueue an `opened` event for the given notification.
    ///
    /// Call when the user taps the notification body (i.e. the default action).
    /// Delegates to the shared `EventTracker` — SILENT, never throws.
    ///
    /// Example (from a `UNUserNotificationCenterDelegate` `didReceive` handler):
    /// ```swift
    /// EspressoNotify.trackOpen(notificationId)
    /// ```
    public static func trackOpen(_ notificationId: UInt) {
        runtime?.eventTracker.trackOpen(notificationId)
    }

    /// Enqueue a `clicked` event for the given notification and action identifier.
    ///
    /// Call when the user taps a custom action button on the notification.
    /// Delegates to the shared `EventTracker` — SILENT, never throws.
    ///
    /// Example:
    /// ```swift
    /// EspressoNotify.trackClick(notificationId, action: response.actionIdentifier)
    /// ```
    public static func trackClick(_ notificationId: UInt, action: String) {
        runtime?.eventTracker.trackClick(notificationId, action: action)
    }

    /// Enqueue a `received` event for the given notification.
    ///
    /// The SDK reports `received` itself for a push its service extension handles; call this only for a push your own code
    /// handles. It is reliable only for an alert push that carries `mutable-content: 1`: a silent push is throttled by the
    /// system and no extension runs for it, so the count can fall short. Silent: it never throws, waits in the offline queue
    /// when the network fails, and sends nothing while the SDK is disabled or waits for consent.
    ///
    /// ```swift
    /// EspressoNotify.trackReceived(notificationId)
    /// ```
    public static func trackReceived(_ notificationId: UInt) {
        runtime?.eventTracker.trackReceived(notificationId)
    }

    /// Enqueue a `dismissed` event for the given notification.
    ///
    /// The SDK reports `dismissed` itself when the person taps the system "Clear" action on a notification it shows; call this
    /// only for a notification your own code handles. iOS gives no callback for a swipe away, so only the explicit dismiss
    /// action is counted. Silent: it never throws, waits in the offline queue when the network fails, and sends nothing while
    /// the SDK is disabled or waits for consent.
    ///
    /// ```swift
    /// EspressoNotify.trackDismissed(notificationId)
    /// ```
    public static func trackDismissed(_ notificationId: UInt) {
        runtime?.eventTracker.trackDismissed(notificationId)
    }
}

// MARK: - Espresso custom events, conversion, flush and stats

extension EspressoNotify {

    /// What waits in the offline queue and what the SDK gave up on.
    public struct QueueStats: Sendable, Equatable {
        /// Events waiting to be sent.
        public let pending: Int
        /// Events given up on since the SDK started: over the cap (500), older than 3 days (an
        /// `app_opened` older than 30 minutes), or refused by the server for good.
        public let dropped: Int

        /// Creates a value; the SDK returns it from `queueStats()`.
        public init(pending: Int, dropped: Int) {
            self.pending = pending
            self.dropped = dropped
        }
    }

    /// Report a business event of your app ("signed_up", "order.completed"). It drives journeys
    /// (event triggers, waits and goals) and is never counted on a notification.
    ///
    /// The name is 1 to 64 letters, digits, `_`, `.`, `:` or `-`, starting with a letter or a
    /// digit; the six names of the delivery lifecycle (`opened`, `clicked`, `received`,
    /// `dismissed`, `converted`, `app_opened`) are refused. An invalid name sends nothing and
    /// reaches `EspressoConfig.onError` as `EspressoNotifyError.invalidArgument`.
    ///
    /// The event is queued with its own `event_id` and sent when the network allows, so a retry is
    /// counted once. It waits for the push token if the device has none yet. Nothing is sent while
    /// consent is missing or the SDK is disabled. SILENT — never throws.
    public static func trackEvent(_ name: String) {
        guard let r = runtime else { return }
        guard EventValidation.isValidCustomEventName(name) else {
            reportInvalid("trackEvent: \"\(name)\" is not a valid event name. Use 1 to 64 letters, digits, \"_\", \".\", \":\" or \"-\", starting with a letter or a digit, and not one of opened, clicked, received, dismissed, converted or app_opened")
            return
        }
        r.eventTracker.trackCustomEvent(name)
    }

    /// Report that the user did what a notification was sent for (bought, signed up): the
    /// `converted` event, which adds to the conversion count of that notification.
    ///
    /// It carries no amount: revenue goes from your server with the secret key to
    /// `POST /v1/conversions`, because a secret key never goes into an app.
    ///
    /// - Parameter notificationId: The numeric id of the notification, as a string of digits
    ///   (`"8123"`), at least 1. Anything else sends nothing and reaches
    ///   `EspressoConfig.onError` as `EspressoNotifyError.invalidArgument`.
    ///
    /// SILENT — never throws.
    public static func trackConversion(_ notificationId: String) {
        guard let r = runtime else { return }
        guard let id = EventValidation.conversionNotificationId(notificationId) else {
            reportInvalid("trackConversion: the value passed is not a notification id. Pass the numeric id of the notification as a string of digits")
            return
        }
        r.eventTracker.trackConversion(notificationId: UInt(id))
    }

    /// Send every event the offline queue holds, now: the wait of an event and a `Retry-After` do
    /// not hold it back. Returns when the pass ends; an event that fails again stays queued. Does
    /// nothing while the SDK is disabled or consent is missing, or while a switch of user is under
    /// way (the queue goes when it ends). Never throws.
    public static func flush() async {
        guard let r = runtime else { return }
        if await r.store.sdkDisabled { return }
        if await r.store.needsConsentGate { return }
        await r.store.flush(.force)
    }

    /// How many events wait in the offline queue, and how many the SDK gave up on.
    public static func queueStats() async -> QueueStats {
        guard let r = runtime else { return QueueStats(pending: 0, dropped: 0) }
        return QueueStats(pending: await r.store.queueCount, dropped: await r.store.droppedCount)
    }

    private static func reportInvalid(_ reason: String) {
        EspressoLog.warn(reason + ". Nothing was sent.")
        runtime?.config.onError?(EspressoNotifyError.invalidArgument(reason))
    }
}

// MARK: - Espresso consent-gating facade

extension EspressoNotify {

    /// Set the user's GDPR/LGPD consent state.
    ///
    /// When `EspressoConfig.requireConsent = true`, the SDK sends nothing and
    /// stores nothing but the consent flag until this method is called with `true`.
    ///
    /// - **Given `true`**: Consent is recorded, persisted to Keychain, the device registers with
    ///   the push token the system delivered while consent was missing (no call from
    ///   your app is needed, in the same session), and all buffered operations are drained and
    ///   sent in order.
    /// - **Given `false`**: Consent is revoked. Future events will be buffered again.
    ///   Events already in the durable offline queue are NOT recalled (they are in-flight or
    ///   will be flushed on the next network path satisfaction).
    ///
    /// When `requireConsent = false` (default), this method is a no-op.
    ///
    /// The service extension reports no `received` event while consent is required and missing.
    ///
    /// ```swift
    /// // In your consent dialog completion handler:
    /// if userAccepted {
    ///     await EspressoNotify.setConsentGiven(true)
    /// }
    /// ```
    ///
    /// SILENT — never throws.
    public static func setConsentGiven(_ given: Bool) async {
        guard let r = runtime else { return }
        await r.consent.setConsentGiven(given)
    }
}

// MARK: - Espresso lifecycle facade

extension EspressoNotify {

    /// Record a push permission status change.
    ///
    /// Call from `applicationDidBecomeActive` / `sceneDidBecomeActive` to detect permission
    /// changes made by the user in Settings while the app was backgrounded.
    ///
    /// The SDK automatically re-checks permission status and emits a `POST /v1/devices/lifecycle`
    /// event with `kind:"permission"` only when the status has changed since the last check.
    /// Repeated calls with the same status are silently dropped (dedup).
    ///
    /// Alternatively, call directly after `EspressoNotify.requestPermission()` to record the
    /// resulting permission status change.
    ///
    /// ```swift
    /// // UIKit AppDelegate:
    /// func applicationDidBecomeActive(_ application: UIApplication) {
    ///     Task {
    ///         let status = await EspressoNotify.getPermissionStatus()
    ///         await EspressoNotify.recordPermissionLifecycle(currentStatus: status.rawValue)
    ///     }
    /// }
    /// ```
    ///
    /// SILENT — best-effort, never throws.
    ///
    /// - Parameter currentStatus: The canonical permission status string ("granted" / "denied" /
    ///   "undetermined"). Use `EspressoNotifyPermissionStatus.rawValue` for type safety.
    public static func recordPermissionLifecycle(currentStatus: String) async {
        guard let tracker = runtime?.lifecycleTracker else { return }
        await tracker.checkAndRecordPermissionChange(currentStatus: currentStatus)
    }

    /// Expose the shared lifecycle tracker for advanced use (e.g. EspressoNotifyFCM).
    /// Internal — callers outside the SDK use the typed facade methods above.
    internal static var lifecycleTracker: LifecycleTracker? {
        runtime?.lifecycleTracker
    }
}

// MARK: - Espresso notification-delegate facade

extension EspressoNotify {

    /// Install the SDK's `UNUserNotificationCenterDelegate` adapter explicitly (the default;
    /// not swizzled).
    ///
    /// Call from `application(_:didFinishLaunchingWithOptions:)` **before returning** —
    /// setting the delegate after launch can lose a cold-start notification tap, because the
    /// OS may deliver `didReceive` before the rest of app launch has finished.
    ///
    /// ```swift
    /// func application(_ application: UIApplication,
    ///                  didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    ///     EspressoNotify.initialize(EspressoConfig(projectId: "pk_..."))
    ///     EspressoNotify.setupNotificationDelegate()
    ///     EspressoNotify.handleColdStart(launchOptions)
    ///     return true
    /// }
    /// ```
    public static func setupNotificationDelegate() {
        runtime?.notificationDelegate.setup(center: LiveNotificationCenterSeam.shared)
    }

    /// OPT-IN, discouraged alternative to `setupNotificationDelegate()`.
    ///
    /// Today this performs the same explicit `UNUserNotificationCenter.delegate` install as
    /// `setupNotificationDelegate()` — Espresso does NOT perform Objective-C method swizzling
    /// of `UIApplicationDelegate`/`UNUserNotificationCenterDelegate` methods. The explicit path
    /// is the supported default specifically to avoid a collision with Firebase's
    /// `FirebaseAppDelegateProxyEnabled` AppDelegate proxy (see `FCMSwizzleDiagnostic.swift`).
    ///
    /// Calling `swizzle()` records `swizzleEnabled = true` so `FCMSwizzleDiagnostic` can warn
    /// when both it and the Firebase proxy are active simultaneously.
    public static func swizzle() {
        swizzleEnabled = true
        setupNotificationDelegate()
    }

    /// Whether the host opted into `EspressoNotify.swizzle()` (discouraged). `false` by default
    /// (explicit `setupNotificationDelegate()` install). Read by `FCMSwizzleDiagnostic` to
    /// detect a collision with Firebase's AppDelegate proxy.
    static var swizzleEnabled: Bool {
        get { _swizzleEnabled }
        set { _swizzleEnabled = newValue }
    }

    /// The adapter instance backing `setupNotificationDelegate()`.
    ///
    /// Exposed so a host app that already owns a `UNUserNotificationCenterDelegate`
    /// conformance can forward `willPresent`/`didReceive` into
    /// `notificationDelegate.handleWillPresent`/`handleNotificationResponse` instead of
    /// (or in addition to) calling `setupNotificationDelegate()`.
    public static var notificationDelegate: EspressoNotificationDelegate {
        get throws { try requireRuntime().notificationDelegate }
    }

    /// Register a handler for taps on notifications.
    ///
    /// Called once for every tap on a notification and for every action button the user chooses,
    /// with the notification id, the custom payload, the `url`, the `actionId` (`nil` for a tap on
    /// the notification itself) and the text typed into a text-input action. A dismissal is not a
    /// tap and reaches no handler. The SDK has already tracked the tap when the handler runs;
    /// tracking does not depend on a handler.
    ///
    /// A tap that arrives while no handler exists (the one that launched the app) is kept, up to
    /// five, and given once to the first handler registered, so register it early in the launch.
    ///
    /// The handler runs on the thread the system used for the tap, the main thread in practice.
    /// See `EspressoConfig.handleDeepLinks` to let the SDK open the link of the notification.
    ///
    /// - Returns: A subscription; call `cancel()` to stop the handler.
    /// - Throws: `EspressoNotifyError.notInitialized` before `initialize(_:)` succeeded.
    @discardableResult
    public static func onNotificationOpened(
        _ handler: @escaping @Sendable (EspressoNotifyOpenedEvent) -> Void
    ) throws -> EspressoNotifySubscription {
        try requireRuntime().openDispatcher.add(handler)
    }

    /// Capture a cold-start remote-notification payload from
    /// `application(_:didFinishLaunchingWithOptions:)`'s `launchOptions`.
    ///
    /// Re-keys the UIKit `[UIApplication.LaunchOptionsKey: Any]` dictionary into
    /// `EspressoLaunchOptionsKey` (the UIKit-free type used internally — see
    /// `NotificationCenterDelegateAdapter.swift`) and forwards to
    /// `notificationDelegate.handleColdStart(launchOptions:)`. After this call, read
    /// `EspressoNotify.notificationDelegate.pendingColdStart` to replay the cold-start tap
    /// (e.g. drive deep-linking) once the host's UI is ready.
    #if canImport(UIKit)
    /// Pass the `launchOptions` of `application(_:didFinishLaunchingWithOptions:)` so a tap that
    /// launched the app is not lost.
    public static func handleColdStart(_ launchOptions: [UIApplication.LaunchOptionsKey: Any]?) {
        let reKeyed: [EspressoLaunchOptionsKey: Any]? = launchOptions.map { options in
            Dictionary(uniqueKeysWithValues: options.map { key, value in
                (EspressoLaunchOptionsKey(key), value)
            })
        }
        runtime?.notificationDelegate.handleColdStart(launchOptions: reKeyed)
    }
    #endif
}

#if canImport(UIKit)
extension EspressoLaunchOptionsKey {
    /// Re-key a real `UIApplication.LaunchOptionsKey` into the UIKit-free mirror used by
    /// `EspressoNotificationDelegate` (see `NotificationCenterDelegateAdapter.swift`).
    init(_ key: UIApplication.LaunchOptionsKey) {
        switch key {
        case .remoteNotification:
            self = .remoteNotification
        case .url:
            self = .url
        default:
            self = .other(key.rawValue)
        }
    }
}
#endif
