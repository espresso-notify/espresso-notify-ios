// APNs token + authorization.
//
// Implements:
//   1. requestPermission(options:) — requestAuthorization([.alert,.badge,.sound]) then
//      registerForRemoteNotifications() on main thread; returns EspressoNotifyPermissionStatus.
//   2. getPermissionStatus() — reads UNAuthorizationStatus, maps to EspressoNotifyPermissionStatus.
//   3. handleDidRegister(deviceToken:) — converts Data → hex lowercase string, calls
//      EspressoNotifyDevices.register(token:hex, provider:"apns"). Silent: errors go to onError, not thrown.
//   4. handleDidFailToRegister(_:) — forwards error to onError; never crashes.
//   5. UNAuthorizationStatus → EspressoNotifyPermissionStatus mapping:
//        .authorized/.provisional/.ephemeral → .granted
//        .denied → .denied
//        all others → .undetermined
//
// Protocol seams allow testing without UIKit/UNUserNotificationCenter on macOS:
//   - NotificationAuthorizationProviding: abstracts UNUserNotificationCenter
//   - ApplicationRegistering: abstracts UIApplication.registerForRemoteNotifications
//
// The production conformances (LiveNotificationCenter, LiveApplication) are guarded with
// #if canImport(UIKit) so swift build on macOS does not pull in UIKit.
//
// Wire-up in host app (UIKit AppDelegate or SwiftUI @UIApplicationDelegateAdaptor):
//   func application(_:didFinishLaunchingWithOptions:) {
//     EspressoNotify.initialize(EspressoConfig(projectId: "pk_..."))
//     Task { try await EspressoNotify.apns.requestPermission() }
//   }
//   func application(_:didRegisterForRemoteNotificationsWithDeviceToken t:Data) {
//     Task { await EspressoNotify.apns.handleDidRegister(deviceToken: t) }
//   }
//   func application(_:didFailToRegisterForRemoteNotificationsWithError e:Error) {
//     EspressoNotify.apns.handleDidFailToRegister(e)
//   }
//
// Token rotation is handled on top of this layer.
//
// Register: POST /v1/devices/register, pushToken camelCase, provider:"apns".

import Foundation
import UserNotifications

#if canImport(UIKit)
import UIKit
#endif

// MARK: - EspressoNotifyPermissionStatus

/// Mapped push permission status exposed by the Espresso SDK.
///
/// Maps over `UNAuthorizationStatus` but hides OS-internal tiers:
///   - `.authorized`, `.provisional`, `.ephemeral` → `.granted`
///   - `.denied` → `.denied`
///   - `.notDetermined` (and any future unknown cases) → `.undetermined`
public enum EspressoNotifyPermissionStatus: String, Sendable, Equatable {
    /// The user has authorized (or provisionally authorized) push notifications.
    case granted
    /// The user has explicitly denied push notifications.
    case denied
    /// The user has not yet been asked.
    case undetermined
}

// MARK: - NotificationAuthorizationProviding (seam)

/// Abstraction over `UNUserNotificationCenter` for testability.
///
/// The real center is wrapped in `LiveNotificationCenter` (UIKit-only).
/// Tests inject `MockNotificationCenter` without importing UIKit.
protocol NotificationAuthorizationProviding: Sendable {
    /// Request authorization for the given options.
    /// Mirrors `UNUserNotificationCenter.requestAuthorization(options:)`.
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool

    /// Return the current authorization status without asking the user.
    /// Returns `UNAuthorizationStatus` directly (avoids needing to instantiate UNNotificationSettings).
    func authorizationStatus() async -> UNAuthorizationStatus
}

// MARK: - ApplicationRegistering (seam)

/// Abstraction over `UIApplication` registration call for testability.
protocol ApplicationRegistering: Sendable {
    /// Registers the app to receive remote (APNs) notifications.
    /// Must be called on the main thread (UIApplication is isolated to the main actor).
    @MainActor func registerForRemoteNotifications()
}

// MARK: - Live conformances (iOS only)

#if canImport(UIKit)

/// Production conformance wrapping `UNUserNotificationCenter.current()`.
final class LiveNotificationCenter: NotificationAuthorizationProviding, @unchecked Sendable {
    static let shared = LiveNotificationCenter()
    private init() {}

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        try await UNUserNotificationCenter.current().requestAuthorization(options: options)
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}

/// Production conformance wrapping `UIApplication.shared`.
final class LiveApplication: ApplicationRegistering, @unchecked Sendable {
    static let shared = LiveApplication()
    private init() {}

    @MainActor func registerForRemoteNotifications() {
        // Must be called on the main thread (contract per Apple docs).
        // In production this is called from handleDidRegister or requestPermission,
        // both of which dispatch to the main actor.
        UIApplication.shared.registerForRemoteNotifications()
    }
}

#endif // canImport(UIKit)

// MARK: - Data.espressoHexToken

extension Data {
    /// Convert raw push token bytes to lowercase hex string without separators.
    ///
    /// This is the canonical APNs token format expected by the backend:
    /// `deviceToken.map { String(format: "%02x", $0) }.joined()`
    ///
    /// Example: `Data([0xDE, 0xAD, 0xBE, 0xEF])` → `"deadbeef"`
    var espressoHexToken: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - APNsProvider

/// Responsible for:
///   - Requesting push authorization via `UNUserNotificationCenter`.
///   - Calling `UIApplication.registerForRemoteNotifications()` on the main thread.
///   - Converting `deviceToken: Data` → lowercase hex and forwarding to `TokenRefreshObserver`
///     which implements the explicit-replace rotation strategy.
///   - Reporting `UNAuthorizationStatus` as `EspressoNotifyPermissionStatus`.
///
/// Injected into `EspressoRuntime` so the Espresso facade can forward AppDelegate callbacks.
/// All UIKit dependency is behind the `NotificationAuthorizationProviding` /
/// `ApplicationRegistering` seams — no direct UIKit import in this file (UIKit already
/// imported via the canImport guard above, but the type's own logic is seam-based).
///
/// `tokenRefreshObserver` is injected here so that `handleDidRegister`
/// routes through the rotation logic (`TokenRefreshObserver.onApnsToken`) rather than
/// calling `devices.register` directly.  When `tokenRefreshObserver` is nil (legacy /
/// test paths that do not set up the observer), the original direct-register path is used.
struct APNsProvider: Sendable {

    // MARK: Dependencies

    let center: any NotificationAuthorizationProviding
    let application: any ApplicationRegistering
    let devices: EspressoNotifyDevices
    let onError: (@Sendable (Error) -> Void)?

    /// Observer that implements token-rotation logic.
    /// When set, `handleDidRegister` routes through this observer.
    /// When nil, falls back to direct `devices.register` (backward-compatible).
    let tokenRefreshObserver: TokenRefreshObserver?

    // MARK: Init

    init(
        center: any NotificationAuthorizationProviding,
        application: any ApplicationRegistering,
        devices: EspressoNotifyDevices,
        onError: (@Sendable (Error) -> Void)?,
        tokenRefreshObserver: TokenRefreshObserver? = nil
    ) {
        self.center               = center
        self.application          = application
        self.devices              = devices
        self.onError              = onError
        self.tokenRefreshObserver = tokenRefreshObserver
    }

    // MARK: - requestPermission

    /// Request push authorization and register for remote notifications.
    ///
    /// Steps:
    ///   1. `requestAuthorization(options:)` — triggers the system prompt if status is undetermined.
    ///   2. `registerForRemoteNotifications()` on the main actor — system calls
    ///      `didRegisterForRemoteNotificationsWithDeviceToken` asynchronously with the token.
    ///      We always call this (even when already authorized) so the system returns a fresh
    ///      (cached) token on every launch, which drives token rotation detection.
    ///   3. Read the current `authorizationStatus` and map it to `EspressoNotifyPermissionStatus`.
    ///
    /// - Parameter options: Authorization options. Default: `[.alert, .badge, .sound]`.
    /// - Returns: The resulting `EspressoNotifyPermissionStatus`.
    /// - Throws: Any error thrown by `requestAuthorization` (e.g. unsupported environment,
    ///           simulator edge cases).
    @discardableResult
    func requestPermission(
        options: UNAuthorizationOptions = [.alert, .badge, .sound]
    ) async throws -> EspressoNotifyPermissionStatus {
        // Step 1: Ask for authorization.
        _ = try await center.requestAuthorization(options: options)

        // Step 2: Register for remote notifications (must be main thread).
        // The system will call didRegisterForRemoteNotificationsWithDeviceToken async.
        // We always do this so every launch gets a fresh/cached token.
        await MainActor.run { application.registerForRemoteNotifications() }

        // Step 3: Read and map the current status.
        return await getPermissionStatus()
    }

    // MARK: - getPermissionStatus

    /// Read the current push permission status without prompting the user.
    func getPermissionStatus() async -> EspressoNotifyPermissionStatus {
        let status = await center.authorizationStatus()
        return Self.mapAuthorizationStatus(status)
    }

    // MARK: - handleDidRegister

    /// Handle `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    ///
    /// Converts `deviceToken: Data` to lowercase hex and routes through the token-refresh
    /// observer when one is configured, or calls `devices.register` directly
    /// as a fallback for backward-compatible test paths.
    ///
    /// Observer handles three cases:
    ///   1. Same token as `store.lastToken` → idempotent re-register (no unregister, no lifecycle).
    ///   2. No prior token → register only.
    ///   3. Different token with known prior → unregister(old), register(new),
    ///      recordLifecycle("subscription", old, new).
    ///
    /// This path is SILENT — errors are forwarded to `onError`, never thrown.
    func handleDidRegister(deviceToken: Data) async {
        let hex = deviceToken.espressoHexToken
        if let observer = tokenRefreshObserver {
            // Route through the token-refresh observer.
            // The observer swallows register/unregister errors internally with `try?`;
            // any errors from mutations surface only if callers inspect the individual operations.
            // The silent contract for handleDidRegister means errors do not propagate here.
            await observer.onApnsToken(hex)
        } else {
            // Fallback: direct register (backward-compatible; used when observer is not wired).
            do {
                try await devices.register(token: hex)
            } catch {
                EspressoLog.error("token registration failed: \(EspressoLog.describe(error))")
                onError?(error)
            }
        }
    }

    // MARK: - handleDidFailToRegister

    /// Handle `application(_:didFailToRegisterForRemoteNotificationsWithError:)`.
    ///
    /// Forwards the error to `onError` if set. Never throws, never crashes.
    func handleDidFailToRegister(_ error: Error) {
        EspressoLog.error("registering for remote notifications failed: \(EspressoLog.describe(error))")
        onError?(error)
    }

    // MARK: - UNAuthorizationStatus mapping (static, testable)

    /// Map `UNAuthorizationStatus` to `EspressoNotifyPermissionStatus`.
    ///
    /// - `.authorized`, `.provisional`, `.ephemeral` → `.granted`
    /// - `.denied` → `.denied`
    /// - `.notDetermined` (and unknown future cases) → `.undetermined`
    ///
    /// `static` so tests can call it directly without constructing an `APNsProvider`.
    static func mapAuthorizationStatus(_ status: UNAuthorizationStatus) -> EspressoNotifyPermissionStatus {
        switch status {
        case .authorized, .provisional:
            return .granted
        case .denied:
            return .denied
        case .notDetermined:
            return .undetermined
        default:
            // .ephemeral (iOS-only, App Clips) is also granted.
            // Using default instead of @unknown default + explicit .ephemeral because
            // .ephemeral is unavailable on macOS (the Swift Package test host).
            // On iOS all known cases are enumerated above except .ephemeral which falls here.
            // Future unknown cases from new OS versions also fall here and return .undetermined
            // — this is intentionally conservative.
            #if canImport(UIKit)
            if #available(iOS 14, *) {
                // On iOS 14+, .ephemeral = App Clips provisional grant → treat as granted.
                // We cannot match `case .ephemeral` at the top because it is macOS-unavailable.
                // Instead we compare the rawValue (4 as of iOS 14 SDK).
                if status.rawValue == UNAuthorizationStatus.ephemeral.rawValue {
                    return .granted
                }
            }
            #endif
            return .undetermined
        }
    }
}
