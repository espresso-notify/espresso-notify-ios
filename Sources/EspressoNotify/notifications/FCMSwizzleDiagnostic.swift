// FCMSwizzleDiagnostic: pure, Firebase-free diagnostic for the
// swizzling conflict between Espresso and Firebase's AppDelegate proxy.
//
// WHY THIS IS IN CORE (not in EspressoNotifyFCM):
//   NotificationCapabilities.current() in Core needs to check for the conflict
//   and include it in the capabilities snapshot. Since Core cannot import
//   FirebaseMessaging, the diagnostic logic must live here as a pure function
//   (no Firebase import required — it only reads Bundle.main.infoDictionary).
//
// THE CONFLICT:
//   Firebase SDK's AppDelegate proxy (FirebaseAppDelegateProxyEnabled defaults to
//   true) intercepts application(_:didRegisterForRemoteNotificationsWithDeviceToken:).
//   When Espresso also swizzles that method, the APNs token may be handled twice or
//   the Firebase path may never see the token, producing the Firebase warning:
//     "No APNS token specified before fetching FCM Token"
//
// MITIGATION:
//   1. Add to your app's Info.plist:
//        <key>FirebaseAppDelegateProxyEnabled</key><false/>
//   2. Forward the APNs token manually in your AppDelegate:
//        func application(_:didRegisterForRemoteNotificationsWithDeviceToken t: Data) {
//            Messaging.messaging().apnsToken = t   // Firebase
//            EspressoNotify.handleDidRegister(deviceToken: t)  // Espresso
//        }
//
// See the firebase-ios-sdk documentation.

import Foundation

// MARK: - FCMSwizzleDiagnostic

/// Pure, Firebase-free diagnostic for the swizzling conflict.
///
/// When both Espresso's AppDelegate swizzling and Firebase's
/// `FirebaseAppDelegateProxyEnabled` proxy are active simultaneously,
/// the APNs token callback may be double-handled or the Firebase FCM token
/// may not be fetched correctly.
///
/// Use `check(espressoSwizzleEnabled:firebaseProxyEnabled:)` for unit tests,
/// and `checkFromBundle(espressoSwizzleEnabled:)` in production (reads `Info.plist`).
///
/// This type lives in Core (not EspressoNotifyFCM) so that `NotificationCapabilities`
/// can include the conflict status without importing FirebaseMessaging.
enum FCMSwizzleDiagnostic {

    // MARK: - Pure check (injectable for testing)

    /// Check for the swizzling conflict given explicit inputs.
    ///
    /// - Parameters:
    ///   - espressoSwizzleEnabled: Whether Espresso's AppDelegate swizzling is active.
    ///                             Default in the current SDK: `false` (explicit forwarding is recommended).
    ///   - firebaseProxyEnabled:   Whether Firebase's `FirebaseAppDelegateProxyEnabled` is `true`
    ///                             (Firebase's default when the key is absent from Info.plist).
    /// - Returns: A human-readable diagnostic string if a conflict is detected, `nil` otherwise.
    static func check(
        espressoSwizzleEnabled: Bool,
        firebaseProxyEnabled: Bool
    ) -> String? {
        guard espressoSwizzleEnabled && firebaseProxyEnabled else {
            return nil
        }
        // Both active → conflict
        return """
        [espresso-notify] D15 conflict detected: Espresso AppDelegate swizzle and \
        FirebaseAppDelegateProxyEnabled are BOTH active. The APNs token callback may \
        be double-handled and the FCM token fetch may fail with "No APNS token specified". \
        Fix: Set FirebaseAppDelegateProxyEnabled=NO in your Info.plist and forward the \
        token manually:
          Messaging.messaging().apnsToken = deviceToken  // in didRegisterForRemoteNotificationsWithDeviceToken
        """
    }

    // MARK: - Bundle-based check (production path)

    /// Check for the conflict by reading `FirebaseAppDelegateProxyEnabled`
    /// from `Bundle.main.infoDictionary`.
    ///
    /// Firebase defaults the proxy to **enabled** when the key is absent.
    /// This mirrors Firebase's own `FIRAppInternal` internal logic for the flag.
    ///
    /// - Parameter espressoSwizzleEnabled: Whether Espresso's own swizzle is active.
    /// - Returns: A diagnostic string if both are active, `nil` otherwise.
    static func checkFromBundle(espressoSwizzleEnabled: Bool) -> String? {
        // Firebase defaults the proxy to `true` when the key is absent.
        // We mirror that default here so the diagnostic fires in the same case Firebase does.
        let proxyEnabled: Bool
        if let value = Bundle.main.object(forInfoDictionaryKey: "FirebaseAppDelegateProxyEnabled") as? Bool {
            proxyEnabled = value
        } else {
            // Key absent → Firebase enables the proxy by default.
            proxyEnabled = true
        }
        return check(espressoSwizzleEnabled: espressoSwizzleEnabled, firebaseProxyEnabled: proxyEnabled)
    }
}

// MARK: - NotificationCapabilities + FCM conflict extension

extension NotificationCapabilities {

    // MARK: FCM swizzle conflict

    /// `true` when the swizzling conflict is detected: Espresso swizzle and
    /// Firebase's AppDelegate proxy are both active, which can cause APNs token
    /// double-handling and broken FCM token fetch.
    ///
    /// When `true`, set `FirebaseAppDelegateProxyEnabled=NO` in your Info.plist
    /// and forward the APNs token manually (see `FCMSwizzleDiagnostic` docs).
    ///
    /// - Parameter espressoSwizzleEnabled: Whether Espresso swizzle is active.
    ///   Pass `false` (the default) when using the recommended explicit-forwarding setup.
    func fcmSwizzleConflict(espressoSwizzleEnabled: Bool = false) -> Bool {
        FCMSwizzleDiagnostic.checkFromBundle(espressoSwizzleEnabled: espressoSwizzleEnabled) != nil
    }
}
