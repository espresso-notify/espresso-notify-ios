// `autoTrack`: the SDK reports `app_opened` and push permission changes
// without app code.
//
// With `EspressoConfig.autoTrack` on (the default) the runtime starts an `AutoTracker`. It watches
// the two application lifecycle notifications:
//
//   did become active   -> one `app_opened` per foreground session (the sentinel the server uses to
//                          credit an influenced open: `POST /v1/notifications/track` with
//                          `notification_id: 0`), then a permission check;
//   will resign active  -> ends the session, so the next activation reports again.
//
// The permission check reads the status without prompting and compares it with the last one the
// app saw, which is kept in the Keychain so a change made in Settings while the app was closed is
// reported at the next launch. The first status ever seen is a baseline, not a change. A change
// goes to `POST /v1/devices/lifecycle` as a `permission` event. A provisional request shows no
// prompt, so no activation follows it: `requestProvisionalPermission()` reports its change itself,
// against the same kept status.
//
// Nothing happens, and nothing is stored, while consent is missing or the SDK is disabled. An app
// that turns `autoTrack` off can call `EspressoNotify.trackAppOpened()` and
// `EspressoNotify.recordPermissionLifecycle(currentStatus:)` itself.

import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

final class AutoTracker: @unchecked Sendable {

    // MARK: - Notification names (cross-platform, like EspressoStore's foreground name)

    static let didBecomeActive: Notification.Name = {
        #if canImport(UIKit)
        return UIApplication.didBecomeActiveNotification
        #elseif canImport(AppKit)
        return NSApplication.didBecomeActiveNotification
        #else
        return Notification.Name("EspressoDidBecomeActive")
        #endif
    }()

    static let willResignActive: Notification.Name = {
        #if canImport(UIKit)
        return UIApplication.willResignActiveNotification
        #elseif canImport(AppKit)
        return NSApplication.willResignActiveNotification
        #else
        return Notification.Name("EspressoWillResignActive")
        #endif
    }()

    // MARK: - Dependencies

    private let center: NotificationCenter
    private let eventTracker: EventTracker
    private let lifecycleTracker: LifecycleTracker
    private let store: EspressoStore
    private let keychain: KeychainStore
    private let permission: @Sendable () async -> EspressoNotifyPermissionStatus
    private let isActive: @Sendable () async -> Bool

    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []

    init(
        center: NotificationCenter = .default,
        eventTracker: EventTracker,
        lifecycleTracker: LifecycleTracker,
        store: EspressoStore,
        keychain: KeychainStore,
        permission: @escaping @Sendable () async -> EspressoNotifyPermissionStatus,
        isActive: @escaping @Sendable () async -> Bool = AutoTracker.applicationIsActive
    ) {
        self.center = center
        self.eventTracker = eventTracker
        self.lifecycleTracker = lifecycleTracker
        self.store = store
        self.keychain = keychain
        self.permission = permission
        self.isActive = isActive
    }

    deinit { stop() }

    /// Whether the app is in the foreground right now.
    static let applicationIsActive: @Sendable () async -> Bool = {
        #if canImport(UIKit)
        return await MainActor.run { UIApplication.shared.applicationState == .active }
        #else
        return false
        #endif
    }

    // MARK: - Start / stop

    /// Watch the lifecycle. When the app is already in the foreground (the SDK started late) the
    /// activation that already happened is reported once.
    func start() {
        lock.withLock {
            guard observers.isEmpty else { return }
            observers = [
                center.addObserver(forName: Self.didBecomeActive, object: nil, queue: nil) { [weak self] _ in
                    guard let self else { return }
                    Task { await self.becameActive() }
                },
                center.addObserver(forName: Self.willResignActive, object: nil, queue: nil) { [weak self] _ in
                    self?.eventTracker.resetAppOpenedSession()
                },
            ]
        }
        Task { [weak self] in
            guard let self, await self.isActive() else { return }
            await self.becameActive()
        }
    }

    func stop() {
        let taken = lock.withLock { () -> [NSObjectProtocol] in
            let current = observers
            observers = []
            return current
        }
        taken.forEach { center.removeObserver($0) }
    }

    // MARK: - Reactions

    /// The app came to the foreground: report `app_opened` once per session, then look at the
    /// permission.
    func becameActive() async {
        // Without consent, or after `disableSDK()`, the SDK does nothing and keeps nothing.
        if await store.sdkDisabled { return }
        if await store.needsConsentGate { return }
        eventTracker.trackAppOpened()
        await checkPermission()
    }

    /// The SDK asked for a permission without a prompt (provisional): no new activation follows,
    /// so the change is reported now. `before` stands in when no status was ever kept.
    func permissionAsked(before: EspressoNotifyPermissionStatus, now: EspressoNotifyPermissionStatus) async {
        if await store.sdkDisabled { return }
        if await store.needsConsentGate { return }
        await report(now, otherwiseFrom: before)
    }

    private func checkPermission() async {
        await report(await permission())
    }

    private func report(_ status: EspressoNotifyPermissionStatus,
                        otherwiseFrom baseline: EspressoNotifyPermissionStatus? = nil) async {
        let current = status.rawValue
        let previous = keychain.string(forKey: KeychainStore.Keys.permissionStatus) ?? baseline?.rawValue
        keychain.set(current, forKey: KeychainStore.Keys.permissionStatus)
        if let previous, previous != current {
            await lifecycleTracker.recordPermissionLifecycle(old: previous, new: current)
        }
    }
}
