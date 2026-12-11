// DeviceInfo: IDFV device_id, app/os version, IANA timezone, BCP-47 locale.
//
// Design:
//   - device_id: iOS → UIDevice.current.identifierForVendor (IDFV); macOS/test → persisted UUID.
//     NEVER IDFA (ASIdentifierManager) — no ATT prompt required.
//     Persisted to Keychain (DeviceInfoKeychain) on first read; stable across calls.
//     Dev-provided override wins.
//     A stored id that has no signing key (the Keychain outlived a reinstall) is replaced by a new random id
//     before the first signed register: the server never accepts a new key for an id it holds.
//   - app_version: CFBundleShortVersionString from Bundle.main. Nil if not set (test host).
//   - os_version: UIDevice.current.systemVersion (iOS) or ProcessInfo.operatingSystemVersionString (macOS).
//   - timezone: TimeZone.current.identifier (IANA format, e.g. "America/Sao_Paulo"). Powers quiet-hours.
//   - locale: the first of Locale.preferredLanguages (the language the person chose in Settings, with the region when the
//     language has one: "pt-BR" on a phone set to Brazilian Portuguese in the US), as BCP-47; sent as `metadata.locale`.
//     Never Locale.current.identifier, which is the REGION format ("en_US") and not the language. The top-level
//     `language` of the register payload is NOT collected here: it is the explicit choice of the app (`setLanguage`).
//   - country/region NOT collected — GeoIP resolved server-side.
//   - device_brand/device_model: the brand ("Apple") and the marketing name of the model ("iPhone 15 Pro Max"),
//     from the hardware identifier of the system. The personal name the person gave the
//     device is NEVER collected.
//
// Acceptance criteria:
//   - device_id resolves IDFV and UUID persisted; never IDFA (grep ASIdentifierManager must be zero).
//   - timezone IANA valid; app_version=CFBundleShortVersionString; locale BCP-47.
//   - Override wins for every field.
//   - No country/region in DeviceInfo.

import Foundation

#if canImport(UIKit)
import UIKit
#endif

// MARK: - DeviceInfoKeychain

/// Lightweight Keychain wrapper for persisting the stable device_id.
///
/// Full Keychain implementation (push_token, external_id, App Group sharing) lives in `KeychainStore`.
/// This subset is the minimal surface needed for device_id persistence.
///
/// Uses `kSecClassGenericPassword` with a configurable `service` so test instances can
/// use unique services for isolation, and the production store uses `"com.espressonotify.sdk"`.
///
/// Thread-safety: Marked `@unchecked Sendable` because the Security framework's Keychain
/// APIs (SecItemCopyMatching, SecItemUpdate, SecItemAdd, SecItemDelete) are documented as
/// thread-safe at the OS level — they hold an internal lock. The class carries no
/// mutable Swift-side state beyond the immutable `service` string, so the `@unchecked`
/// annotation is sound. Future maintainers: if mutable Swift-side fields are added to
/// this class, thread-safety must be re-evaluated (add a lock or convert to an actor).
final class DeviceInfoKeychain: @unchecked Sendable {

    /// Key under which the device_id is stored (shared constant avoids typos).
    static let deviceIdKey = "espresso.deviceId"

    private let service: String

    /// Optional Keychain access-group (kSecAttrAccessGroup).
    ///
    /// When non-nil, device_id is written into the shared App Group
    /// Keychain (the same one `KeychainStore` uses for pushToken/signing_secret) so the NSE
    /// (separate process) can read device_id to sign trackReceived with the correct identity
    /// context. When nil (default), device_id stays in the app-only Keychain.
    ///
    /// NSE cross-process note: the NSE runs in a SEPARATE process with separate entitlements.
    /// Without a matching kSecAttrAccessGroup pointing to a shared App Group it CANNOT read
    /// this item. Production wiring passes config.appGroupId here whenever an App Group is
    /// configured.
    private let accessGroup: String?

    /// Storage backend: the system keychain in production, in-memory in unit tests.
    private let backend: any KeychainBackend

    convenience init(service: String = "com.espressonotify.sdk", accessGroup: String? = nil) {
        self.init(service: service, accessGroup: accessGroup, backend: SystemKeychainBackend())
    }

    internal init(service: String = "com.espressonotify.sdk",
                  accessGroup: String? = nil,
                  backend: any KeychainBackend) {
        self.service     = service
        self.accessGroup = accessGroup
        self.backend     = backend
    }

    // MARK: - String read/write/delete

    /// Read a UTF-8 string value for `key`, or `nil` if not found.
    func string(forKey key: String) -> String? {
        backend.read(service: service, accessGroup: accessGroup, key: key)
    }

    /// Persist a UTF-8 string value for `key`.  Overwrites any existing entry.
    func set(_ value: String, forKey key: String) {
        backend.write(value, service: service, accessGroup: accessGroup, key: key)
    }

    /// Remove a stored entry.  No-op if the key does not exist.
    func delete(forKey key: String) {
        backend.remove(service: service, accessGroup: accessGroup, key: key)
    }
}

// MARK: - DeviceInfoOverrides

/// Developer-supplied overrides for device fields.
///
/// When a field is non-nil, it replaces the auto-collected value.
/// Any nil field falls back to the SDK's auto-collected value.
/// Developer-supplied values always win.
struct DeviceInfoOverrides: Sendable {
    /// Override for device_id (stable device identifier, max 128 chars).
    /// When set, the auto-collected IDFV/UUID is not used.
    var deviceId: String?
    /// Override for app_version (e.g. "2.1.0").
    var appVersion: String?
    /// Override for os_version (e.g. "17.4").
    var osVersion: String?
    /// Override for timezone (IANA, e.g. "America/Sao_Paulo").
    var timezone: String?
    /// Override for locale, the language of the device (BCP-47, e.g. "pt-BR").
    var locale: String?
    /// Override for the brand of the device (e.g. "Apple").
    var deviceBrand: String?
    /// Override for the model of the device (e.g. "iPhone 15 Pro Max").
    var deviceModel: String?

    init(
        deviceId: String? = nil,
        appVersion: String? = nil,
        osVersion: String? = nil,
        timezone: String? = nil,
        locale: String? = nil,
        deviceBrand: String? = nil,
        deviceModel: String? = nil
    ) {
        self.deviceId   = deviceId
        self.appVersion = appVersion
        self.osVersion  = osVersion
        self.timezone   = timezone
        self.locale     = locale
        self.deviceBrand = deviceBrand
        self.deviceModel = deviceModel
    }
}

// MARK: - DeviceInfo

/// Collected device metadata sent in the register/metadata payloads.
///
/// Fields:
///   - `deviceId`   → `device_id` (top-level, max 128 chars)
///   - `appVersion` → `app_version` (top-level + metadata)
///   - `osVersion`  → `os_version` (top-level + metadata)
///   - `timezone`   → `timezone` (top-level; IANA, e.g. "America/Sao_Paulo")
///   - `locale`     → `metadata.locale` (BCP-47, e.g. "pt-BR"): the preferred language of the device
///   - `deviceBrand` → `device_brand` (top-level; "Apple")
///   - `deviceModel` → `device_model` (top-level; the marketing name of the model, e.g. "iPhone 15 Pro Max")
///
/// The top-level `language` is not here: only the app writes it, through `EspressoNotifyDevices.setLanguage`.
///
/// country/region are NOT present — GeoIP is resolved server-side.
/// The personal name the person gave the device is NOT present either: it is never read.
struct DeviceInfo: Sendable {
    let deviceId: String
    /// `nil` when `CFBundleShortVersionString` is absent (e.g. in test hosts).
    let appVersion: String?
    let osVersion: String
    let timezone: String
    /// The preferred language of the device, with its region when it has one (BCP-47).
    let locale: String
    /// The brand of the device ("Apple"); empty when the platform does not say it.
    let deviceBrand: String
    /// The model of the device ("iPhone 15 Pro Max"), or the raw identifier when the table does not know it;
    /// empty when the platform does not say it.
    let deviceModel: String

    /// The fields of the device, with the brand and the model empty when nobody reported them.
    ///
    /// The defaults keep every call that builds a `DeviceInfo` with the five fields of before working.
    init(
        deviceId: String,
        appVersion: String?,
        osVersion: String,
        timezone: String,
        locale: String,
        deviceBrand: String = "",
        deviceModel: String = ""
    ) {
        self.deviceId    = deviceId
        self.appVersion  = appVersion
        self.osVersion   = osVersion
        self.timezone    = timezone
        self.locale      = locale
        self.deviceBrand = deviceBrand
        self.deviceModel = deviceModel
    }

    // MARK: - Factory

    /// Collect device info, honouring developer-supplied overrides.
    ///
    /// - Parameters:
    ///   - overrides: Developer-supplied values that win over auto-collected ones.
    ///   - keychain:  Keychain store used to persist the stable device_id across calls.
    ///                Defaults to the SDK production keychain (`"com.espressonotify.sdk"`).
    ///   - persist:   `false` writes nothing to the Keychain (while consent is missing
    ///                the SDK keeps nothing but the consent flag). The IDFV is stable, so nothing
    ///                is lost; `ConsentCoordinator` stores the id when consent is given.
    ///   - signingKey: Looks for the signing key of the device; `nil` when the SDK does not sign. The Keychain keeps the
    ///                device id through a reinstall and the signing key does not always follow it, and the server never
    ///                accepts a new key for a device id it already holds: a stored id that has no key can never
    ///                sign, so the device starts with a new id before its first signed register. The
    ///                rule reads nothing else: a `wipeLocalData` keeps or drops the id and the key together,
    ///                so a wipe never leaves an id without its key. A key that cannot be read (`unknown`) keeps the id.
    static func current(
        overrides: DeviceInfoOverrides = .init(),
        keychain: DeviceInfoKeychain = DeviceInfoKeychain(),
        persist: Bool = true,
        signingKey: (() -> SigningKeyPresence)? = nil
    ) -> DeviceInfo {
        // ── device_id ───────────────────────────────────────────────────────────
        // Priority: override → persisted UUID → IDFV (iOS) / new UUID (macOS)
        let did: String
        if let ov = overrides.deviceId {
            // Developer override: persist it to keychain so subsequent calls without an
            // override continue returning the same overridden value.
            //
            // ⚠️ Sticky-override behaviour (intentional, but potentially surprising):
            // Once a developer override is persisted here, removing the override on a later
            // call does NOT revert to IDFV. The keychain entry written here will be found
            // first (line below this block) and returned instead of IDFV.
            // To revert to IDFV, callers must explicitly call:
            //   keychain.delete(forKey: DeviceInfoKeychain.deviceIdKey)
            // and then call DeviceInfo.current() again without an override.
            did = String(ov.prefix(128))
            if persist { keychain.set(did, forKey: DeviceInfoKeychain.deviceIdKey) }
        } else if let persisted = keychain.string(forKey: DeviceInfoKeychain.deviceIdKey) {
            if signingKey?() == .absent {
                // Reinstall: the Keychain kept the id and the key did not come back. IDFV is the same after a
                // reinstall and would give the held id back, so the new id is a fresh UUID, never IDFV.
                did = UUID().uuidString
                if persist {
                    keychain.set(did, forKey: DeviceInfoKeychain.deviceIdKey)
                } else {
                    // Nothing is stored while consent is missing: the old id goes, and `ConsentCoordinator`
                    // writes the id of this run when consent is given.
                    keychain.delete(forKey: DeviceInfoKeychain.deviceIdKey)
                }
            } else {
                did = persisted
            }
        } else {
            // First call: generate from IDFV (iOS) or a fresh UUID (macOS / test host).
            let generated = Self.generateDeviceId()
            if persist { keychain.set(generated, forKey: DeviceInfoKeychain.deviceIdKey) }
            did = generated
        }

        // ── app_version ─────────────────────────────────────────────────────────
        let appVersion: String? = overrides.appVersion
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)

        // ── os_version ──────────────────────────────────────────────────────────
        let osVersion: String = overrides.osVersion ?? Self.systemVersion()

        // ── timezone ────────────────────────────────────────────────────────────
        // TimeZone.current.identifier is the IANA timezone string (e.g. "America/Sao_Paulo").
        let timezone: String = overrides.timezone ?? TimeZone.current.identifier

        // ── locale (BCP-47) ─────────────────────────────────────────────────────
        // The language the person chose in Settings, first of the preferred list, so a phone set to Brazilian
        // Portuguese with the region of the US sends "pt-BR" and not "en-US" (the region alone is never sent).
        let locale: String = overrides.locale ?? Self.deviceLocale()

        // ── device_brand and device_model ────────────────────────────────────────
        // Which phone the user has: the brand and the marketing name of the model, from the hardware
        // identifier of the system. An identifier the table does not know travels as it is.
        let deviceBrand: String = overrides.deviceBrand ?? DeviceModel.brand
        let deviceModel: String = overrides.deviceModel ?? DeviceModel.modelName()

        return DeviceInfo(
            deviceId: did,
            appVersion: appVersion,
            osVersion: osVersion,
            timezone: timezone,
            locale: locale,
            deviceBrand: deviceBrand,
            deviceModel: deviceModel
        )
    }

    /// The BCP-47 tag of the preferred language of the device: the first of `preferredLanguages`
    /// with hyphens, else the `identifier` of the current locale normalized the same way (a POSIX `pt_BR` is `pt-BR`).
    /// The parameters are the system values by default; a test passes its own.
    static func deviceLocale(
        preferredLanguages: [String] = Locale.preferredLanguages,
        currentIdentifier: String = Locale.current.identifier
    ) -> String {
        let chosen = preferredLanguages.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? currentIdentifier
        return chosen.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "-")
    }

    // MARK: - Private platform helpers

    /// Generate a stable device identifier.
    ///
    /// iOS: `UIDevice.current.identifierForVendor` (IDFV) — does NOT require ATT prompt.
    ///      Changes when all apps from the vendor are removed / after a clean OS reinstall.
    ///      NEVER uses `ASIdentifierManager` (IDFA).
    ///
    /// macOS / test environment: a fresh `UUID().uuidString`.
    ///      Persisted to keychain immediately so subsequent calls return the same value.
    private static func generateDeviceId() -> String {
        #if canImport(UIKit)
        if let idfv = onMainActor({ UIDevice.current.identifierForVendor?.uuidString }) {
            return idfv
        }
        // IDFV can be nil if the device is not yet unlocked after restart (very rare).
        // Fall back to a random UUID; it will be replaced by IDFV on the next app launch.
        return UUID().uuidString
        #else
        // macOS (Swift Package tests): no UIDevice, no IDFV → fresh UUID.
        return UUID().uuidString
        #endif
    }

    #if canImport(UIKit)
    /// `UIDevice` is isolated to the main actor (iOS 18 SDK, Swift 6). The SDK can be set up from any thread, so a read
    /// from the main thread runs in place and one from another thread waits for the main queue; the values are the same.
    private static func onMainActor<T: Sendable>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated(body)
        }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }
    #endif

    /// Platform OS version string.
    ///
    /// iOS:   `UIDevice.current.systemVersion` (e.g. "17.4")
    /// macOS: Derived from `ProcessInfo.processInfo.operatingSystemVersion` (e.g. "14.4.1")
    private static func systemVersion() -> String {
        #if canImport(UIKit)
        return onMainActor { UIDevice.current.systemVersion }
        #else
        let v = ProcessInfo.processInfo.operatingSystemVersion
        // Format as "major.minor.patch", omitting trailing .0 for readability.
        if v.patchVersion == 0 {
            if v.minorVersion == 0 {
                return "\(v.majorVersion)"
            }
            return "\(v.majorVersion).\(v.minorVersion)"
        }
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        #endif
    }
}

// MARK: - TimeZoneWatcher

/// Watches `NSSystemTimeZoneDidChange` and tells the SDK once per change.
///
/// Changes that come close together (the system posts the notification again while the person moves between zones)
/// are folded into one: the watcher waits `debounce` seconds (5 by default) after the last notification, then reads
/// the zone of the device and calls `onChange` with it. `onChange` decides whether anything is sent (consent, the
/// disabled flag, a zone that is the one already sent). The zone is the one of the device; the app cannot set it.
///
/// `@unchecked Sendable` is justified: the only mutable state is the observer and the waiting task, both behind the lock.
final class TimeZoneWatcher: @unchecked Sendable {

    private let center: NotificationCenter
    private let debounce: TimeInterval
    private let currentZone: @Sendable () -> String
    private let onChange: @Sendable (String) async -> Void
    private let lock = NSLock()
    private var observer: NSObjectProtocol?
    private var waiting: Task<Void, Never>?

    init(
        center: NotificationCenter = .default,
        debounce: TimeInterval = 5,
        currentZone: @escaping @Sendable () -> String = { TimeZone.autoupdatingCurrent.identifier },
        onChange: @escaping @Sendable (String) async -> Void
    ) {
        self.center = center
        self.debounce = debounce
        self.currentZone = currentZone
        self.onChange = onChange
    }

    /// Starts watching; a second call does nothing.
    func start() {
        lock.lock(); defer { lock.unlock() }
        guard observer == nil else { return }
        observer = center.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: nil) { [weak self] _ in
            self?.changed()
        }
    }

    /// Stops watching and drops a change still waiting.
    func stop() {
        lock.lock()
        let old = observer
        let task = waiting
        observer = nil
        waiting = nil
        lock.unlock()
        if let old { center.removeObserver(old) }
        task?.cancel()
    }

    private func changed() {
        lock.lock(); defer { lock.unlock() }
        guard observer != nil else { return }
        waiting?.cancel()
        let wait = debounce
        let read = currentZone
        let send = onChange
        waiting = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, wait) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await send(read())
        }
    }
}
