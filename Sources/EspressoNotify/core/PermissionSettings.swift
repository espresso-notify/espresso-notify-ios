// Open the system's settings for this app's notifications.
//
// iOS 16 added an address for the notification page of one app; iOS 15 only has the app's page in
// Settings. The application is behind `URLOpening`, so the choice is testable on the macOS test host.

import Foundation

#if canImport(UIKit)
import UIKit
#endif

// MARK: - URLOpening (protocol seam for testing)

/// The part of `UIApplication` that opens the Settings app.
protocol URLOpening: Sendable {
    /// The notification settings of this app; `nil` where the system has no such page (iOS 15).
    @MainActor var notificationSettingsURL: URL? { get }
    /// The page of this app in Settings.
    @MainActor var appSettingsURL: URL? { get }
    /// Opens `url`. A refusal is logged and never thrown.
    @MainActor func open(_ url: URL)
}

#if canImport(UIKit)

/// Production conformance over `UIApplication.shared`.
final class LiveSettingsOpener: URLOpening {
    static let shared = LiveSettingsOpener()
    private init() {}

    @MainActor var notificationSettingsURL: URL? {
        if #available(iOS 16, *) {
            return URL(string: UIApplication.openNotificationSettingsURLString)
        }
        return nil
    }

    @MainActor var appSettingsURL: URL? { URL(string: UIApplication.openSettingsURLString) }

    @MainActor func open(_ url: URL) {
        Task { @MainActor in
            if await !UIApplication.shared.open(url) {
                EspressoLog.warn("openNotificationSettings: the system did not open Settings")
            }
        }
    }
}

#else

/// macOS test host: there is no Settings page to open.
final class LiveSettingsOpener: URLOpening {
    static let shared = LiveSettingsOpener()
    private init() {}

    @MainActor var notificationSettingsURL: URL? { nil }
    @MainActor var appSettingsURL: URL? { nil }
    @MainActor func open(_ url: URL) {}
}

#endif

// MARK: - EspressoNotify settings API

extension EspressoNotify {

    /// Opens the notification settings of your app in the Settings app, where the user can turn notifications
    /// on again after a refusal: the system does not show the permission prompt a second time.
    ///
    /// On iOS 16 and later it opens the notification page of the app; on iOS 15 it opens the page of the app
    /// in Settings. It never throws, and before `initialize(_:)` it does nothing.
    @MainActor
    public static func openNotificationSettings() {
        openNotificationSettings(opener: LiveSettingsOpener.shared)
    }

    /// Test seam: same as `openNotificationSettings()` with an injectable `opener`.
    @MainActor
    static func openNotificationSettings(opener: any URLOpening) {
        guard isInitialized else {
            EspressoLog.warn("openNotificationSettings ignored: call EspressoNotify.initialize(_:) first")
            return
        }
        guard let url = opener.notificationSettingsURL ?? opener.appSettingsURL else { return }
        opener.open(url)
    }
}
