// Consent decides what the SDK may send.
//
// With `requireConsent: true` and no consent the SDK sends nothing and stores nothing but the
// consent flag. Two things follow that this file owns:
//
//   1. A push token the system hands over while consent is missing is held in memory (never
//      written) and registered the moment `setConsentGiven(true)` runs, in the same session, with
//      no call from the app (`ConsentCoordinator`).
//   2. The Notification Service Extension runs in its own process and has no config. The app
//      leaves two non-secret flags in the App Group defaults and the extension asks
//      `NSEConsent.reportingAllowed` before it sends a `received` event or writes a queue entry.

import Foundation

// MARK: - NSEConsent

/// The consent state the app shares with the Notification Service Extension.
package enum NSEConsent {

    /// Whether the extension may report a `received` event.
    ///
    /// `false` after the app called `disableSDK()`, whatever the consent. Otherwise `true` when the app
    /// did not ask for consent, or asked and the user gave it. `true` as well
    /// when there is no App Group (the extension cannot reach the token then and reports nothing
    /// anyway). A missing consent flag counts as "not given" once the app asked for consent.
    package static func reportingAllowed(appGroupId: String?) -> Bool {
        guard let appGroupId, let defaults = UserDefaults(suiteName: appGroupId) else { return true }
        if defaults.bool(forKey: KeychainStore.Flags.sdkDisabled) { return false }
        return allows(requireConsent: defaults.bool(forKey: KeychainStore.Flags.requireConsent),
                      consentGiven: defaults.bool(forKey: KeychainStore.Flags.consentGiven))
    }

    /// The rule itself: consent matters only when the app asked for it.
    static func allows(requireConsent: Bool, consentGiven: Bool) -> Bool {
        !requireConsent || consentGiven
    }
}

// MARK: - ConsentCoordinator

/// Applies a consent change: stores it, tells the extension, and registers the device that was
/// waiting for it.
struct ConsentCoordinator: Sendable {
    let store: EspressoStore
    let keychainStore: KeychainStore
    let tokenRefreshObserver: TokenRefreshObserver

    /// `EspressoNotify.setConsentGiven(_:)`.
    ///
    /// Granting consent registers the push token the system delivered while consent was missing
    /// (`TokenRefreshObserver.registerHeldToken`). Revoking it registers nothing.
    func setConsentGiven(_ given: Bool) async {
        await store.setConsentGiven(given, keychainStore: keychainStore)
        guard given else { return }
        // An unlink mark that waited for consent gets its attempt.
        tokenRefreshObserver.devices.attemptUnlinkAtStartUp()
        // The device id is kept from now on: until consent the SDK stored nothing but the flag
        // (the id itself is stable, the IDFV, so nothing was lost).
        if keychainStore.string(forKey: KeychainStore.Keys.deviceId) == nil, let id = await store.deviceId, !id.isEmpty {
            keychainStore.set(id, forKey: KeychainStore.Keys.deviceId)
        }
        await tokenRefreshObserver.registerHeldToken()
    }

    /// `EspressoNotify.enableSDK()`: turn the SDK back on and register the token that arrived while
    /// it was off. Consent is not given again.
    func enableSDK() async {
        await store.setSDKDisabled(false)
        // An unlink mark that waited for the SDK to be on again gets its attempt.
        tokenRefreshObserver.devices.attemptUnlinkAtStartUp()
        await tokenRefreshObserver.registerHeldToken()
    }
}
