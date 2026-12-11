// Espresso Notify sample app - the application delegate and what it forwards to the SDK.
//
// An app that uses SwiftUI gets the APNs token only through a UIApplicationDelegate, wired with
// @UIApplicationDelegateAdaptor (see SampleApp). The delegate has four jobs, all one-liners here:
//
//   didFinishLaunching                   start the SDK, install its notification delegate, register
//                                        the tap handler, replay a tap that launched the app
//   didRegisterForRemoteNotifications    EspressoNotify.handleDidRegister(deviceToken:)
//   didFailToRegisterForRemoteNotifications  EspressoNotify.handleDidFailToRegister(_:)
//   didReceiveRemoteNotification         EspressoNotify.handleRemoteNotification(userInfo:)
//
// The calls the SDK needs are in `PushForwarder`, which has no UIKit in it, so a unit test can
// check that the delegate hands over exactly what the system gave it.

import Foundation
import EspressoNotify
#if canImport(UIKit)
import UIKit
#endif

// MARK: - What the sample shows as example data

enum SampleConstants {
    /// The project key (public, `pk_...`) from the dashboard. Replace it.
    static let projectKey = "pk_YOUR_PROJECT_KEY"
    /// The App Group shared by the app and its service extension. Replace it with yours.
    static let appGroup = "group.com.example.espressosample"
    /// The URL scheme of the deep link the test notification carries.
    static let urlScheme = "espressosample"
}

// MARK: - The SDK configuration

enum SampleConfig {

    /// The configuration of the sample. Every choice below has a reason:
    /// - `appGroupId` lets the service extension report `received` and show images;
    /// - `handleDeepLinks` with an allow-list opens the link of a tap, and only links of this app;
    /// - pinning is opt-in: no pins ship with the SDK. To pin, pass the SPKI hashes of your
    ///   certificate chain in `pins` (and `requirePinning: true` to refuse requests without them).
    static func make(projectKey: String = SampleConstants.projectKey,
                     onError: (@Sendable (Error) -> Void)? = { print("EspressoNotify: \($0.localizedDescription)") }) -> EspressoConfig {
        EspressoConfig(
            projectId: projectKey,
            appGroupId: SampleConstants.appGroup,
            handleDeepLinks: true,
            deepLinkAllowList: ["\(SampleConstants.urlScheme)://"],
            onError: onError
        )
    }
}

// MARK: - The forwarding, without UIKit

/// The four SDK calls a delegate makes. `live` is the SDK; a test passes its own closures.
struct PushForwarder: Sendable {
    var registered: @Sendable (Data) async -> Void
    var failed: @Sendable (Error) -> Void
    var remote: @Sendable ([AnyHashable: Any]) -> Bool

    static let live = PushForwarder(
        registered: { await EspressoNotify.handleDidRegister(deviceToken: $0) },
        failed: { EspressoNotify.handleDidFailToRegister($0) },
        remote: { EspressoNotify.handleRemoteNotification(userInfo: $0) }
    )

    /// `didRegisterForRemoteNotificationsWithDeviceToken`: hand the APNs token to the SDK.
    func didRegister(deviceToken: Data) {
        let registered = registered
        Task { await registered(deviceToken) }
    }

    /// `didFailToRegisterForRemoteNotificationsWithError`.
    func didFailToRegister(_ error: Error) { failed(error) }

    /// `didReceiveRemoteNotification`: true when the push is one of Espresso Notify.
    func didReceiveRemote(userInfo: [AnyHashable: Any]) -> Bool { remote(userInfo) }
}

// MARK: - The delegate

#if canImport(UIKit)
final class SampleAppDelegate: NSObject, UIApplicationDelegate {

    var forwarder = PushForwarder.live

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // 1. Start the SDK. It throws a typed error for an invalid key and never crashes the app.
        do { try EspressoNotify.initialize(SampleConfig.make()) }
        catch { print("EspressoNotify.initialize failed: \(error.localizedDescription)") }

        // 2. Install the SDK's notification delegate BEFORE launch returns: a tap that launched the
        //    app can arrive at once, and iOS shows no foreground banner without it.
        EspressoNotify.setupNotificationDelegate()
        EspressoNotify.handleColdStart(launchOptions)

        // 3. Be told about every tap (the one that launched the app is kept until here).
        _ = try? EspressoNotify.onNotificationOpened { event in
            Task { @MainActor in SampleModel.shared.record(event) }
        }
        return true
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        forwarder.didRegister(deviceToken: deviceToken)
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        forwarder.didFailToRegister(error)
    }

    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        // Silent pushes and visible ones both arrive here. The SDK never counts a silent push as received.
        _ = forwarder.didReceiveRemote(userInfo: userInfo)
        completionHandler(.newData)
    }
}
#endif
