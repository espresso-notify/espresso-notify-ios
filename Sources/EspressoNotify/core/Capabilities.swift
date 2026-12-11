// `EspressoNotify.capabilities()`: a diagnostic snapshot of what the SDK is set up to do.
//
// The keys of `dictionary` start with the shared set of the SDKs (`capabilities.keys` of the shared constants),
// the same ones the Android report carries, so one support tool reads both. The report never holds
// the project key, a push token, an identity or the App Group id: only booleans, the provider, the
// log level and the SDK version.

import Foundation

/// A snapshot of how the SDK is configured and what it can do right now, for support and debugging.
///
/// It is safe to log or attach to a bug report: it never contains the project key, a push token,
/// an external id or the App Group id.
public struct EspressoCapabilities: Sendable, Equatable {
    /// `true` after ``EspressoNotify/initialize(_:)`` succeeded (and until ``EspressoNotify/destroy()``).
    public let initialized: Bool
    /// The provider of the push tokens: `.apns` (the default, also before `initialize`) or `.fcm`.
    public let provider: EspressoProvider
    /// Whether `app_opened` and permission changes are reported without app code.
    public let autoTrack: Bool
    /// Whether the SDK sends nothing until consent is given.
    public let requireConsent: Bool
    /// Whether the user gave consent (`setConsentGiven(true)`); `false` until then.
    public let consentGiven: Bool
    /// What the SDK writes to the unified log.
    public let logLevel: EspressoNotifyLogLevel
    /// Whether TLS certificate pinning is active.
    public let pinningActive: Bool
    /// Whether outgoing requests are signed.
    public let signingEnabled: Bool
    /// The SDK version.
    public let sdkVersion: String
    /// Whether an App Group is configured for the Notification Service Extension (the id itself is never reported).
    public let appGroupConfigured: Bool
    /// Whether a tap on a notification may open its link (`EspressoConfig.handleDeepLinks`).
    public let handleDeepLinks: Bool
    /// Whether the SDK's own delegate is installed on the notification center right now.
    public let delegateInstalled: Bool
    /// Whether `EspressoNotify.attest()` can run here: the device supports App Attest and request signing is on.
    public let attestationAvailable: Bool

    /// The same report as a dictionary. Its keys are the shared set (`initialized`, `provider`,
    /// `autoTrack`, `requireConsent`, `consentGiven`, `logLevel`, `pinningActive`, `signingEnabled`,
    /// `sdkVersion`) plus `appGroupConfigured`, `handleDeepLinks`, `delegateInstalled` and
    /// `attestationAvailable`. `provider` and `logLevel` are upper-case names (`"APNS"`, `"ERROR"`),
    /// the spelling Android uses.
    public var dictionary: [String: any Sendable] {
        [
            "initialized": initialized,
            "provider": provider.rawValue.uppercased(),
            "autoTrack": autoTrack,
            "requireConsent": requireConsent,
            "consentGiven": consentGiven,
            "logLevel": logLevel.reportName,
            "pinningActive": pinningActive,
            "signingEnabled": signingEnabled,
            "sdkVersion": sdkVersion,
            "appGroupConfigured": appGroupConfigured,
            "handleDeepLinks": handleDeepLinks,
            "delegateInstalled": delegateInstalled,
            "attestationAvailable": attestationAvailable,
        ]
    }
}

extension EspressoNotifyLogLevel {
    /// The upper-case name of the level in the report (`"ERROR"`).
    fileprivate var reportName: String {
        switch self {
        case .none: return "NONE"
        case .error: return "ERROR"
        case .warn: return "WARN"
        case .info: return "INFO"
        case .verbose: return "VERBOSE"
        }
    }
}

extension EspressoNotify {

    /// A diagnostic snapshot of the SDK: what it is configured to do and what it can do now.
    ///
    /// Never throws and works before ``initialize(_:)`` (`initialized` is `false` and the other
    /// values are the defaults). It never contains the project key, a push token, an identity or the
    /// App Group id, so it can go into a log or a bug report.
    public static func capabilities() -> EspressoCapabilities {
        guard let runtime else {
            return EspressoCapabilities(
                initialized: false, provider: .apns, autoTrack: false, requireConsent: false, consentGiven: false,
                logLevel: .error, pinningActive: EspressoPinning.pinningEnabled, signingEnabled: false,
                sdkVersion: version, appGroupConfigured: false, handleDeepLinks: false, delegateInstalled: false,
                attestationAvailable: false)
        }
        let config = runtime.config
        return EspressoCapabilities(
            initialized: true,
            provider: config.provider,
            autoTrack: config.autoTrack,
            requireConsent: config.requireConsent,
            consentGiven: runtime.keychainStore.string(forKey: KeychainStore.Keys.consentGiven) == "1",
            logLevel: config.logLevel,
            pinningActive: EspressoPinning.pinningEnabled,
            signingEnabled: config.signingEnabled,
            sdkVersion: version,
            appGroupConfigured: !(config.appGroupId ?? "").isEmpty,
            handleDeepLinks: config.handleDeepLinks,
            delegateInstalled: runtime.notificationDelegate.isInstalled,
            attestationAvailable: runtime.appAttest.service.isSupported && config.signingEnabled)
    }
}
