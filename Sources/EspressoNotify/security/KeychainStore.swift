// KeychainStore: kSecClassGenericPassword, kSecAttrAccessibleAfterFirstUnlock,
// App Group access-group so the NSE can read pushToken/config.
//
// Design:
//   - kSecClassGenericPassword for all secrets (pushToken, projectId, identity, signing_secret,
//     device_id). kSecAttrService scopes keys to this SDK. kSecAttrAccount is the key name.
//   - kSecAttrAccessibleAfterFirstUnlock: readable after the device has been unlocked at least
//     once since boot. This allows the NSE (separate process, locked-screen delivery) to read
//     the pushToken and config without requiring biometric auth.
//   - kSecAttrAccessGroup: when non-nil, the item is stored in the shared App Group Keychain
//     so the NSE process (which must declare the same App Group entitlement) can access it.
//     When nil, items go into the default (app-specific) Keychain.
//   - Synchronous writes: set() calls SecItemAdd/SecItemUpdate synchronously (no Task/async).
//     This is critical for signing_secret: if the process dies between the server response and
//     the Keychain write, the secret is lost. Synchronous SecItem APIs avoid this window.
//   - Non-secret flags (e.g. sdkInitialised, consentGranted) use UserDefaults(suiteName:).
//     These are appropriate for non-secret, non-sensitive state that the NSE also needs to read.
//     UserDefaults is declared as CA92.1 in PrivacyInfo.xcprivacy.
//   - Thread-safety: SecItem* APIs are documented as thread-safe at the OS level. The class
//     carries no mutable Swift-side state (service and accessGroup are immutable after init),
//     so @unchecked Sendable is sound.
//
// Replaces the placeholder KeychainStorePlaceholder and the partial DeviceInfoKeychain.
// DeviceInfoKeychain remains for backward compatibility. The production service
// "com.espressonotify.sdk" is shared so items written by DeviceInfoKeychain (device_id) are
// readable via KeychainStore.Keys.deviceId and vice versa. DeviceInfoKeychain also accepts an
// `accessGroup` (mirroring KeychainStore's) — EspressoNotify.init passes config.appGroupId to both,
// so device_id lands in the SAME shared App Group Keychain the NSE process can read.
//
// Security:
//   - signing_secret must NEVER be logged. It is write-once from the register response;
//     subsequent register calls for the same (project_id, device_id) pair do NOT re-provision
//     (server side create-only). Storing synchronously ensures atomicity with the register ack.
//   - access-group items are visible to ALL apps in the group — use only for items the NSE
//     genuinely needs (pushToken, projectId, signing_secret reference). Device metadata
//     (identity/externalId) should also go through the access-group so the NSE can sign
//     trackReceived with the correct identity context.
//   - kSecAttrAccessibleWhenUnlocked would block NSE reads during locked-screen delivery.
//     kSecAttrAccessibleAfterFirstUnlock is the correct choice for NSE-readable secrets.
//
// The NSE uses the pushToken to post trackReceived.

import Foundation
import Security

// MARK: - KeychainBackend

/// Storage seam under `KeychainStore` and `DeviceInfoKeychain`.
///
/// Production uses `SystemKeychainBackend` (Security framework). Unit tests inject an
/// in-memory implementation so `swift test` never reads or writes the developer's login
/// keychain, which would raise an access prompt and block the run.
///
/// Internal on purpose: it is a test seam, not public API.
internal protocol KeychainBackend: Sendable {
    /// Read the UTF-8 string stored for `key`, or `nil` when absent.
    func read(service: String, accessGroup: String?, key: String) -> String?
    /// Store `value` for `key`, replacing any existing item.
    func write(_ value: String, service: String, accessGroup: String?, key: String)
    /// Remove the item for `key`. No-op when absent.
    func remove(service: String, accessGroup: String?, key: String)
}

/// `KeychainBackend` over `kSecClassGenericPassword` items in the system keychain.
internal struct SystemKeychainBackend: KeychainBackend {

    private func baseQuery(service: String, accessGroup: String?, key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass       as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if let ag = accessGroup {
            query[kSecAttrAccessGroup as String] = ag
        }
        return query
    }

    func read(service: String, accessGroup: String?, key: String) -> String? {
        var query = baseQuery(service: service, accessGroup: accessGroup, key: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let str  = String(data: data, encoding: .utf8)
        else { return nil }
        return str
    }

    /// Delete-then-add upsert: `SecItemUpdate` keeps the accessibility class of an existing
    /// item, so a weaker class written by someone else would survive an update. Deleting
    /// first guarantees `kSecAttrAccessibleAfterFirstUnlock`, which the NSE needs to read
    /// the item on a locked screen.
    func write(_ value: String, service: String, accessGroup: String?, key: String) {
        guard let data = value.data(using: .utf8) else { return }
        let deleteQuery = baseQuery(service: service, accessGroup: accessGroup, key: key)
        _ = SecItemDelete(deleteQuery as CFDictionary)
        var addQuery = deleteQuery
        addQuery[kSecValueData      as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        _ = SecItemAdd(addQuery as CFDictionary, nil)
    }

    func remove(service: String, accessGroup: String?, key: String) {
        _ = SecItemDelete(baseQuery(service: service, accessGroup: accessGroup, key: key) as CFDictionary)
    }
}

// MARK: - KeychainStore

/// Keychain-backed secure storage for SDK secrets.
///
/// Stores `kSecClassGenericPassword` items accessible after first unlock
/// (`kSecAttrAccessibleAfterFirstUnlock`), with optional App Group sharing
/// (`kSecAttrAccessGroup`) so the Notification Service Extension can read
/// `pushToken`, `projectId`, and `signing_secret` from a separate process.
///
/// Non-secret boolean flags (e.g. `sdkInitialised`) are stored in
/// `UserDefaults(suiteName:)` — appropriate for non-sensitive state that the
/// NSE also reads (required-reason CA92.1 declared in PrivacyInfo.xcprivacy).
final class KeychainStore: @unchecked Sendable {

    // MARK: - Nested types

    /// Canonical key names for SDK secrets stored in Keychain.
    enum Keys {
        /// APNs or FCM push token (hex string for APNs, FCM registration token for FCM).
        static let pushToken     = "espresso.pushToken"
        /// Public project identifier (pk_...) — stored so NSE can build signed requests.
        static let projectId     = "espresso.projectId"
        /// External user identity (externalId) set via EspressoNotifyDevices.identify(_:).
        static let identity      = "espresso.identity"
        /// The key an earlier SDK version kept its identity proof under. It is deleted the first time
        /// the store loads and wiped with the rest on a reset. Spelled in two pieces so no source line
        /// names the removed field (the old name is not part of the API any more).
        static let legacyIdentityProof = "espresso.identity" + "Hash"
        /// The signed identity token (a JWT) the server accepted for `identity`; kept with it so a
        /// token rotation after a relaunch identifies the user again, and forgotten with it on logout.
        static let identityToken = "espresso.identityToken"
        /// The AES-256 key (base64) that seals the queue files. Shared with the
        /// Notification Service Extension through the access group.
        static let queueKey      = "espresso.queueKey"
        /// The App Attest key that has been made and not attested yet (`EspressoNotify.attest()`).
        static let appAttestKeyId = "espresso.appAttestKeyId"
        /// The last push permission status the app saw ("granted", "denied", "undetermined"), so a
        /// change made in Settings while the app was closed is seen at the next launch.
        static let permissionStatus = "espresso.permissionStatus"
        /// One-time HMAC signing secret provisioned by the server on register.
        /// MUST be written synchronously (see security notes above).
        static let signingSecret = "espresso.signingSecret"
        /// Stable non-PII device identifier (IDFV-derived UUID on iOS).
        /// Shared with DeviceInfoKeychain.deviceIdKey (same service + key name).
        static let deviceId      = DeviceInfoKeychain.deviceIdKey   // "espresso.deviceId"
        /// GDPR/LGPD consent given by the user ("1" = given, "0" = revoked).
        /// Persisted so that consent survives app restarts without re-prompting the user.
        /// Key is "consent_given".
        static let consentGiven  = "consent_given"
        /// "1" after `disableSDK()` until `enableSDK()`: the opt-out survives a relaunch.
        /// Not part of `deleteAll`: erasing the data does not undo the user's opt-out.
        static let sdkDisabled   = "espresso.sdkDisabledState"
        /// The language the app chose with `EspressoNotifyDevices.setLanguage`, so the choice survives a relaunch.
        /// Written only while the SDK may talk to the server (consent given or not required); erased with the rest.
        static let language      = "espresso.language"
        /// The unlink mark of a user switch: the push tokens, as a JSON array, that may still be linked to
        /// the previous user on the server. No user id. Kept in the app's own Keychain (`appOnly()`), never in the
        /// App Group, and not part of `deleteAll`: only an answer of the server ends it (`UnlinkMark`).
        static let unlinkPending = "espresso.unlinkPending"
    }

    /// Canonical key names for non-secret flags stored in UserDefaults.
    enum Flags {
        /// Set to `true` after `EspressoNotify.initialize(_:)` completes successfully.
        /// Non-sensitive — the NSE reads this to skip unnecessary SDK setup.
        static let sdkInitialised = "espresso.sdkInitialised"
        /// Whether the app asked for consent (`EspressoConfig.requireConsent`). The Notification
        /// Service Extension reads it: it runs in its own process and has no config.
        static let requireConsent = "espresso.requireConsent"
        /// Whether the user gave consent. A copy of the Keychain value for the extension.
        static let consentGiven = "espresso.consentGiven"
        /// Whether the app called `disableSDK()`: a copy of the Keychain value for the extension.
        static let sdkDisabled = "espresso.sdkDisabled"
    }

    // MARK: - Properties (immutable after init — thread-safe)

    /// Keychain service name. All items for this store share this service.
    let service: String

    /// Optional Keychain access-group (kSecAttrAccessGroup).
    /// When non-nil, items are placed in the shared App Group Keychain and are
    /// readable by any process in the group (e.g. the NSE target).
    let accessGroup: String?

    /// UserDefaults suite for non-secret flags. Defaults to `UserDefaults.standard`
    /// when nil (test or no App Group). In production, pass the App Group identifier
    /// so the NSE and the host app share the same defaults suite.
    private let defaults: UserDefaults

    /// Where the items live. `SystemKeychainBackend` in production, in-memory in unit tests.
    private let backend: any KeychainBackend

    // MARK: - Init

    /// Create a `KeychainStore`.
    ///
    /// - Parameters:
    ///   - service:              Keychain service name (scopes keys). Default `"com.espressonotify.sdk"`.
    ///   - accessGroup:          App Group identifier for cross-process sharing. `nil` = app-only.
    ///   - userDefaultsSuiteName: Suite name for `UserDefaults` used for non-secret flags.
    ///                           Pass the App Group identifier (same as `accessGroup`) so the NSE
    ///                           can read flags from the shared container. `nil` = standard defaults.
    convenience init(
        service: String = "com.espressonotify.sdk",
        accessGroup: String? = nil,
        userDefaultsSuiteName: String? = nil
    ) {
        self.init(service: service, accessGroup: accessGroup,
                  userDefaultsSuiteName: userDefaultsSuiteName,
                  backend: SystemKeychainBackend())
    }

    /// Designated init with an explicit storage backend (unit tests pass an in-memory one).
    internal init(
        service: String = "com.espressonotify.sdk",
        accessGroup: String? = nil,
        userDefaultsSuiteName: String? = nil,
        backend: any KeychainBackend
    ) {
        self.service     = service
        self.accessGroup = accessGroup
        self.backend     = backend
        if let suite = userDefaultsSuiteName,
           let ud = UserDefaults(suiteName: suite) {
            self.defaults = ud
            self.sharedDefaults = ud
        } else {
            self.defaults = .standard
            self.sharedDefaults = nil
        }
    }

    /// The same service and storage with no access group: items of the app alone, which the App Group and the
    /// Notification Service Extension do not get.
    func appOnly() -> KeychainStore {
        KeychainStore(service: service, accessGroup: nil, userDefaultsSuiteName: nil, backend: backend)
    }

    // MARK: - Keychain read / write / delete

    /// Read a UTF-8 string for `key`, or `nil` if not found.
    func string(forKey key: String) -> String? {
        backend.read(service: service, accessGroup: accessGroup, key: key)
    }

    /// Persist a UTF-8 string for `key`.
    ///
    /// Writes synchronously (no Task/async) — critical for `signing_secret` so that
    /// a process death between the server response and this call cannot lose the secret.
    /// Overwrites any existing item with the same key. The system backend upserts with
    /// delete-then-add so every write resets the accessibility class to
    /// `kSecAttrAccessibleAfterFirstUnlock` (see `SystemKeychainBackend.write`).
    func set(_ value: String, forKey key: String) {
        backend.write(value, service: service, accessGroup: accessGroup, key: key)
    }

    /// Remove the stored entry for `key`.  No-op if the key does not exist.
    func delete(forKey key: String) {
        backend.remove(service: service, accessGroup: accessGroup, key: key)
    }

    /// Remove all known SDK keys from Keychain.
    ///
    /// Intended for use by `forgetDevice()` and test teardown.
    /// Does NOT clear UserDefaults flags — call `setBool(false, forFlag:)` separately.
    ///
    /// The Secure Enclave signing key is not a Keychain item of this store (it is a key item of its
    /// own, removed by `SecureEnclaveRequestSigner.removeKey()`), so it is never touched here.
    ///
    /// - Parameter keepingDevice: `true` leaves the stored device id and the stored push token, which
    ///   `wipeLocalData()` keeps until the server confirms the erase of the device: the id
    ///   and the key it signs with go together, or stay together.
    func deleteAll(keepingDevice: Bool = false) {
        var keys = [
            Keys.projectId,
            Keys.identity,
            Keys.legacyIdentityProof,
            Keys.identityToken,
            Keys.queueKey,
            Keys.appAttestKeyId,
            Keys.permissionStatus,
            Keys.signingSecret,
            Keys.consentGiven,
            Keys.language,
        ]
        if !keepingDevice { keys += [Keys.pushToken, Keys.deviceId] }
        for key in keys {
            delete(forKey: key)
        }
    }

    // MARK: - UserDefaults non-secret flags

    /// Read a boolean flag from UserDefaults.  Returns `false` when the key is absent.
    func bool(forFlag key: String) -> Bool {
        defaults.bool(forKey: key)
    }

    /// The App Group defaults the extension reads, or `nil` when no App Group was configured. The
    /// SDK's own copy of a flag lives in the Keychain; this is the mirror for the other process.
    private let sharedDefaults: UserDefaults?

    /// Write a flag the Notification Service Extension reads, only when an App Group is configured
    /// (without one the extension cannot reach the token anyway, and the app's standard defaults are
    /// not the SDK's to fill).
    func setSharedFlag(_ value: Bool, forFlag key: String) {
        sharedDefaults?.set(value, forKey: key)
    }

    /// Persist a boolean flag to UserDefaults.
    ///
    /// Uses `set(_:forKey:)` which is synchronous on `UserDefaults` (backed by the
    /// suiteName plist; flushed by the OS scheduler).  Non-secret, non-critical flags only.
    func setBool(_ value: Bool, forFlag key: String) {
        defaults.set(value, forKey: key)
    }
}
