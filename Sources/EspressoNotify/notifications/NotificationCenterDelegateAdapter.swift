// UNUserNotificationCenterDelegate adapter: willPresent / didReceive,
// explicit setup (default) + swizzle() opt-in, cold-start via launchOptions.
//
// Design:
//   - `EspressoNotificationDelegate` is the single `UNUserNotificationCenterDelegate`
//     conformance shipped by the SDK. It is installed EXPLICITLY by default
//     (`EspressoNotify.setupNotificationDelegate()`, called from the host's
//     `application(_:didFinishLaunchingWithOptions:)` BEFORE returning — otherwise a
//     cold-start tap is lost) — never via AppDelegate swizzling unless the host opts in
//     via `EspressoNotify.swizzle()` (discouraged: avoids Firebase proxy collision).
//   - `willPresent`: completes with `EspressoConfig.foregroundPresentationOptions`, by default
//     `[.banner, .list, .badge, .sound]` (iOS 14+ foreground presentation options; `.alert` is
//     deprecated). A `seenForeground` dedup set absorbs
//     the iOS 18 double-fire bug (forums.developer.apple.com/forums/thread/769323) for the
//     SIDE-EFFECT path only — `completionHandler` is still invoked on every call (the OS
//     requires it every time it calls the delegate).
//   - `didReceive`: routes by `actionIdentifier`:
//       UNNotificationDefaultActionIdentifier → trackOpen
//       UNNotificationDismissActionIdentifier → trackDismissed (explicit "Clear" only;
//         swipe-away is NOT observable by iOS)
//       any other (custom action id)          → trackClick(action:)
//     A response is a tap on a message of Espresso Notify only when `NotificationID.espressoTap`
//     reads the key `notificationId` (no other key) as a string of 1 to 15 digits with no leading
//     zero ("8123", what the backend sends) or a whole number up to 2^53 - 1; any other response
//     is acknowledged and nothing else happens. The parsing is defensive since
//     userInfo is attacker-influenced. `completionHandler` is ALWAYS called, even when the
//     response is not a tap on a message of Espresso Notify or the action identifier is
//     unrecognised. One response is reported once: a response the OS delivers twice (same
//     request identifier and action) is tracked and routed the first time only.
//   - `routeDeepLink` is forwarded to an injected `EspressoDeepLinkRouter` (no-op default)
//     for non-dismiss actions only. Routing on UNNotificationDismissActionIdentifier is
//     semantically wrong (the user rejected the notification); only default-tap and custom
//     action identifiers trigger deep-link routing.
//   - `handleColdStart(launchOptions:)` inspects `launchOptions[.remoteNotification]` and
//     stashes it in `pendingColdStart` so the host can replay the cold-start tap (e.g. to
//     drive deep-linking) once its UI is ready. Uses `EspressoLaunchOptionsKey` (a local
//     mirror of `UIApplication.LaunchOptionsKey`) so this file — and its tests — do not
//     require importing UIKit (UIKit is unavailable on the macOS test host; see Package.swift).
//   - `extractGroupId`: returns `threadIdentifier` if present, else `apns-collapse-id`,
//     else nil. threadIdentifier takes priority (it is the iOS-native grouping key; the
//     collapse-id is APNs's de-dup/replace mechanism, surfaced here for SDKs that want to
//     coordinate grouping with collapse behaviour). Deeper grouping/summary/badge strategy
//     is built on this read-only extraction primitive.
//   - Crash-safety: `handleNotificationResponse` wraps the event-sink + deep-link-router
//     calls in `do/catch` — `EspressoEventSink`/`EspressoDeepLinkRouter` are declared `throws`
//     specifically so a future implementation that surfaces an error has a real throwing call
//     site to catch (today's conformances never throw, but the guard is in place either way).
//     Any caught error is forwarded to the adapter's own `onError` for diagnostics — it is
//     NEVER allowed to propagate into the OS callback. `completionHandler` is invoked
//     unconditionally, success or failure.
//   - Protocol seams: `EspressoEventSink` / `EspressoDeepLinkRouter` / `NotificationCenterSeam`
//     abstract `EventTracker`, host deep-link routing, and `UNUserNotificationCenter.delegate`
//     respectively so tests can run without instantiating real `UNNotification`/
//     `UNNotificationResponse` objects (their initialisers are unavailable to app code).

import Foundation
import UserNotifications

// MARK: - EspressoEventSink (seam over EventTracker)

/// Abstraction over the SDK's event-tracking surface (`EventTracker`).
///
/// `EspressoNotificationDelegate` depends on this protocol rather than on `EspressoNotify.events`
/// directly so unit tests can inject a spy without a live `EspressoRuntime`.
///
/// Methods are `throws` (even though today's conformances never throw) so that
/// `EspressoNotificationDelegate`'s top-level `do/catch` has a real throwing call site
/// to guard — any future implementation that surfaces an error (rather than swallowing it
/// internally) is automatically crash-safe: the error is caught and forwarded to
/// `EspressoConfig.onError` instead of propagating into the OS callback.
protocol EspressoEventSink: Sendable {
    /// Notification tap via the default action (user tapped the notification body).
    func trackOpen(_ notificationId: UInt) throws
    /// Notification explicitly dismissed (`UNNotificationDismissActionIdentifier`, e.g. "Clear"/✕).
    /// NOTE: swipe-away is NOT observable by iOS — this only fires for the explicit
    /// dismiss action. Documented honest limitation, not faked parity with Android.
    func trackDismissed(_ notificationId: UInt) throws
    /// A custom notification action button was tapped.
    func trackClick(_ notificationId: UInt, action: String) throws
    /// Notification delivered (confirmed receipt).
    ///
    /// Only reliable from the NSE on alert pushes with `mutable-content:1`.
    /// Silent pushes are throttled by Apple and do NOT trigger the NSE reliably (honest limit).
    /// The EventTracker implementation enqueues via the offline store (SILENT, never throws).
    func trackReceived(_ notificationId: UInt) throws
    /// The `received` the SDK reports on a tap when nothing else reported it. It carries
    /// `implicit: true` so the server can tell it from a delivery confirmation, and it is not delayed, so it is
    /// queued before the `opened` of the same tap.
    func trackReceivedImplicit(_ notificationId: UInt) throws
    /// App came to foreground — triggers influenced-open correlation server-side.
    ///
    /// Posts sentinel `{notification_id:0, event:"app_opened", push_token}` to
    /// POST /v1/notifications/track. The backend correlates against
    /// recent sends to this push_token within the last 30 minutes — the client NEVER sends
    /// the window. Session-debounced: exactly one event per foreground activation per session.
    /// A direct `opened` event (user tapped) suppresses influenced-open credit server-side.
    /// SILENT best-effort.
    func trackAppOpened() throws

    /// Developer-invoked conversion event — completes the 6-event set.
    ///
    /// Posts `{event:"converted", notification_id:<id>, push_token:<token>}` to
    /// `POST /v1/notifications/track`. A conversion carries no amount (the server ignores one;
    /// revenue goes from the customer's server to `POST /v1/conversions`).
    ///
    /// SILENT — never throws, never crashes the host app.
    func trackConversion(notificationId: UInt) throws
}

extension EspressoEventSink {
    /// A sink without its own implicit form reports a plain `received`.
    func trackReceivedImplicit(_ notificationId: UInt) throws { try trackReceived(notificationId) }
}

// MARK: - EspressoDeepLinkRouter (seam over host deep-link navigation)

/// Abstraction over host-app deep-link routing, invoked once per `didReceive` tap
/// (any action — default, custom, or dismiss) with the raw notification `userInfo`.
///
/// Default conformance (`NoOpDeepLinkRouter`) is used when the host has not configured
/// `EspressoNotify.deepLinkRouter` — `routeDeepLink` becomes a harmless no-op rather than a crash.
protocol EspressoDeepLinkRouter: Sendable {
    func routeDeepLink(_ userInfo: [AnyHashable: Any]) throws
}

/// Default no-op router used when the host app has not configured deep-link routing.
struct NoOpDeepLinkRouter: EspressoDeepLinkRouter, Sendable {
    init() {}
    func routeDeepLink(_ userInfo: [AnyHashable: Any]) {}
}

// MARK: - NotificationCenterSeam (seam over UNUserNotificationCenter.delegate)

/// Abstraction over `UNUserNotificationCenter`'s `delegate` setter so tests can verify
/// `setup(center:)` without touching the live, process-wide notification center.
protocol NotificationCenterSeam: Sendable {
    func setDelegate(_ delegate: (any UNUserNotificationCenterDelegate)?)
    /// The delegate the center holds now; `destroy()` clears it only when it is the SDK's own.
    var currentDelegate: AnyObject? { get }
}

extension NotificationCenterSeam {
    /// A seam that cannot report its delegate never lets `destroy()` clear it.
    var currentDelegate: AnyObject? { nil }
}

/// Production conformance wrapping `UNUserNotificationCenter.current()`.
final class LiveNotificationCenterSeam: NotificationCenterSeam, @unchecked Sendable {
    static let shared = LiveNotificationCenterSeam()
    private init() {}

    func setDelegate(_ delegate: (any UNUserNotificationCenterDelegate)?) {
        UNUserNotificationCenter.current().delegate = delegate
    }

    var currentDelegate: AnyObject? { UNUserNotificationCenter.current().delegate }
}

// MARK: - EspressoLaunchOptionsKey

/// Local mirror of the subset of `UIApplication.LaunchOptionsKey` this SDK cares about.
///
/// UIKit is unavailable on the macOS test host (see Package.swift platform notes), so this
/// file — and `EspressoNotificationDelegate.handleColdStart` — cannot reference
/// `UIApplication.LaunchOptionsKey` directly without breaking `swift build`/`swift test` on
/// macOS. Host apps on iOS pass their real `[UIApplication.LaunchOptionsKey: Any]` dictionary
/// through `EspressoNotify.handleColdStart(_:)` (core/EspressoNotify.swift), which re-keys it into this
/// type before forwarding to the adapter.
enum EspressoLaunchOptionsKey: Hashable, Sendable {
    case remoteNotification
    case url
    /// Catch-all for any other UIKit launch-options key — preserved by raw description so
    /// re-keying never silently drops information, even though this adapter does not act on it.
    case other(String)
}

// MARK: - EspressoNotificationDelegate

/// The SDK's single `UNUserNotificationCenterDelegate` conformance.
///
/// Installed explicitly via `EspressoNotify.setupNotificationDelegate()` (default) or, if the host
/// opts in, via `EspressoNotify.swizzle()` (discouraged; see the header of
/// NotificationCenterDelegateAdapter.swift and FCMSwizzleDiagnostic.swift).
///
/// `@unchecked Sendable` is justified because:
///  - `eventSink` / `deepLinkRouter` are themselves `Sendable`.
///  - `seenForeground` and `pendingColdStart` are only ever mutated from delegate callbacks,
///    which the OS dispatches serially on the main thread; a lock additionally protects
///    `seenForeground`/`pendingColdStart` against being read from a background `Task` (e.g. a
///    host reading `pendingColdStart` off the main thread after `applicationDidFinishLaunching`).
public final class EspressoNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {

    // MARK: Dependencies

    private let eventSink: any EspressoEventSink
    private let deepLinkRouter: any EspressoDeepLinkRouter
    /// Receives the taps after they are tracked: the app's handlers and the allow-listed link.
    private let opening: (any NotificationOpening)?
    /// What `willPresent` completes with.
    private let foregroundOptions: UNNotificationPresentationOptions
    /// The app's per-message foreground hook; the config default applies when none is set.
    private let foregroundHook: ForegroundHook
    /// Clears the badge (and, with its flag, the delivered notifications of the SDK) when a notification is opened.
    let badgeOnOpen: BadgeOnOpen
    /// Diagnostic hook for errors caught by the top-level try/catch in
    /// `handleWillPresent`/`handleNotificationResponse`. Mirrors `EspressoConfig.onError` —
    /// never used to decide control flow (completion is always called regardless).
    private let onError: (@Sendable (Error) -> Void)?
    /// The App Group of the app, where the extension leaves its `received` markers.
    private let appGroupId: String?

    // MARK: State

    private let lock = NSLock()
    /// iOS 18 willPresent double-fire guard (forums.developer.apple.com/forums/thread/769323).
    /// Tracks `request.identifier`s already seen so SIDE-EFFECTS (not the completion handler,
    /// which is always invoked) can be emitted at most once per identifier.
    private var seenForeground = Set<String>()
    /// The notification ids this process already reported `received` for (foreground fallback or implicit on tap), so a
    /// tap does not report it again. Bounded.
    private var reportedReceived: [UInt] = []
    private static let reportedReceivedLimit = 200

    /// The last responses handled, as "<request id>|<action id>", so that a response delivered
    /// twice (or forwarded by the host and also received here) is tracked once. Bounded.
    private var handledResponses: [String] = []
    private static let handledResponsesLimit = 50

    /// Backing storage for `pendingColdStart`, guarded by `lock` (see the property below).
    private var installedCenter: (any NotificationCenterSeam)?
    private var _pendingColdStart: [AnyHashable: Any]?

    /// Cold-start payload captured by `handleColdStart(launchOptions:)`, set when the app was
    /// launched (from a cold/terminated state) by tapping a remote notification. `nil` when the
    /// app was launched normally or `launchOptions` had no `.remoteNotification` entry.
    ///
    /// Both the read here and the write in `handleColdStart` acquire `lock` — this property may
    /// legitimately be read from a background `Task` (e.g. a host reading it shortly after
    /// `applicationDidFinishLaunching` returns), concurrently with `handleColdStart` running on
    /// the main thread.
    public var pendingColdStart: [AnyHashable: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return _pendingColdStart
    }

    /// The options a foreground notification is presented with unless the app chooses others.
    static let defaultForegroundOptions: UNNotificationPresentationOptions = [.banner, .list, .badge, .sound]

    // MARK: Init

    init(
        eventSink: any EspressoEventSink,
        deepLinkRouter: any EspressoDeepLinkRouter = NoOpDeepLinkRouter(),
        opening: (any NotificationOpening)? = nil,
        foregroundOptions: UNNotificationPresentationOptions = EspressoNotificationDelegate.defaultForegroundOptions,
        foregroundHook: ForegroundHook = .shared,
        badgeOnOpen: BadgeOnOpen = BadgeOnOpen(),
        onError: (@Sendable (Error) -> Void)? = nil,
        appGroupId: String? = nil
    ) {
        self.eventSink = eventSink
        self.deepLinkRouter = deepLinkRouter
        self.opening = opening
        self.foregroundOptions = foregroundOptions
        self.foregroundHook = foregroundHook
        self.badgeOnOpen = badgeOnOpen
        self.onError = onError
        self.appGroupId = appGroupId
        super.init()
    }

    // MARK: - setup (delegate installation)

    /// Install `self` as the `UNUserNotificationCenter` delegate via the given seam.
    ///
    /// Call from `application(_:didFinishLaunchingWithOptions:)` BEFORE returning — if the
    /// delegate is set after the method returns, a cold-start notification tap can be lost
    /// (the OS may deliver `didReceive` before the app finishes its own launch sequence).
    func setup(center: any NotificationCenterSeam) {
        lock.withLock { installedCenter = center }
        center.setDelegate(self)
    }

    /// Whether this adapter is the delegate its center holds right now (`false` before ``setup(center:)``,
    /// after ``teardown()`` and when the host replaced it). Read by `EspressoNotify.capabilities()`.
    var isInstalled: Bool {
        guard let center = lock.withLock({ installedCenter }) else { return false }
        return center.currentDelegate === self
    }

    /// The `destroy()` path: gives the center's delegate back, but only when it is still this
    /// adapter. A delegate the host (or another library) set after ours stays untouched, and a
    /// second call, or a call before ``setup(center:)``, does nothing.
    func teardown() {
        guard let center = lock.withLock({ () -> (any NotificationCenterSeam)? in
            defer { installedCenter = nil }
            return installedCenter
        }) else { return }
        if center.currentDelegate === self { center.setDelegate(nil) }
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// `UNUserNotificationCenterDelegate`: shows a notification that arrives in the foreground with
    /// `EspressoConfig.foregroundPresentationOptions`.
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Resolve threadIdentifier from "thread_id" in userInfo.
        // UNNotification.request.content is immutable here (willPresent receives the delivered
        // content), so we cannot set threadIdentifier on it directly. The resolved value is
        // surfaced through the handleWillPresent(requestId:userInfo:completion:) overload —
        // hosts that own the delegate and have a mutable copy can apply it. The NSE base class
        // (EspressoNotificationServiceBase) applies threadIdentifier to bestAttemptContent before
        // delivery, which is the correct mutation point for foreground grouping.
        let content = notification.request.content
        handleWillPresent(
            requestId: notification.request.identifier,
            userInfo: content.userInfo,
            title: content.title,
            body: content.body
        ) { options, _ in
            completionHandler(options)
        }
    }

    /// `UNUserNotificationCenterDelegate`: a tap, a button or a reply. The SDK reports it, calls the
    /// `onNotificationOpened` handlers and opens an allowed link.
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        handleNotificationResponse(response, completionHandler: completionHandler)
    }

    /// Core `didReceive` logic taking the system's response, for a host that owns the
    /// `UNUserNotificationCenterDelegate` conformance and forwards into this adapter. It carries
    /// the text the user typed into a text-input action, which the three-argument form cannot.
    public func handleNotificationResponse(
        _ response: UNNotificationResponse,
        completionHandler: @escaping () -> Void
    ) {
        handleNotificationResponse(
            requestId: response.notification.request.identifier,
            actionIdentifier: response.actionIdentifier,
            userInfo: response.notification.request.content.userInfo,
            userText: (response as? UNTextInputNotificationResponse)?.userText,
            completionHandler: completionHandler
        )
    }

    // MARK: - handleWillPresent (host-delegation helper)

    /// Core `willPresent` logic with thread-identifier grouping.
    ///
    /// Resolves `threadIdentifier` from `userInfo["thread_id"]` (falling back to
    /// `"com.espresso.notify.default"`) and passes it alongside the presentation options
    /// to `completion`. The resolved `threadIdentifier` should be applied to
    /// `UNMutableNotificationContent.threadIdentifier` by callers that have access to the
    /// mutable content object (e.g. the NSE base class, or a host-owned delegate).
    ///
    /// Completes with `EspressoConfig.foregroundPresentationOptions` (default
    /// `[.banner, .list, .badge, .sound]`; `.alert` is deprecated as of iOS 14 in favour of
    /// `.banner`/`.list`). The dedup set only controls the "emit side-effect
    /// once" semantic for a given `request.identifier` (iOS 18 double-fire); the completion
    /// handler itself is invoked on every call, since the OS requires it.
    ///
    /// **apns-collapse-id**: For notification replacement/collapse configure `apns-collapse-id`
    /// in the backend push payload (multi-provider APNs dispatch). This is a server-side
    /// APNs header — it cannot be set by the iOS client after delivery.
    ///
    /// Wrapped in `do/catch` so a throwing side-effect never propagates to the host's
    /// OS-callback entry point.
    public func handleWillPresent(
        requestId: String,
        userInfo: [AnyHashable: Any],
        completion: @escaping (UNNotificationPresentationOptions, String) -> Void
    ) {
        handleWillPresent(requestId: requestId, userInfo: userInfo, title: nil, body: nil, completion: completion)
    }

    /// The same, with the title and body of the push for the app's foreground hook.
    func handleWillPresent(
        requestId: String,
        userInfo: [AnyHashable: Any],
        title: String?,
        body: String?,
        completion: @escaping (UNNotificationPresentationOptions, String) -> Void
    ) {
        lock.lock()
        let isFirstSighting = seenForeground.insert(requestId).inserted
        lock.unlock()
        // A visible push in the foreground that the extension did not report is reported here, once
        // per id. A silent push is never reported.
        if isFirstSighting { reportReceivedIfNoExtension(userInfo) }
        let threadIdentifier = NSEHelpers.resolveThreadIdentifier(from: userInfo)
        // The app's hook, when set, decides this push in place of the config default. It changes how the push
        // shows and nothing it reports.
        let options = foregroundHook.decide(
            EspressoForegroundNotification(
                notificationId: NotificationID.parse(from: userInfo),
                title: title?.isEmpty == false ? title : nil,
                body: body?.isEmpty == false ? body : nil,
                data: NotificationOpenDispatcher.customPayload(from: userInfo)),
            default: foregroundOptions)
        completion(options, threadIdentifier)
    }

    /// Reports `received` for a visible push of Espresso Notify unless the extension left its marker.
    private func reportReceivedIfNoExtension(_ userInfo: [AnyHashable: Any]) {
        guard !SilentPushHandler.isSilent(userInfo: userInfo),
              let id = NotificationID.parse(from: userInfo) else { return }
        if let appGroupId, ReceivedMarkers.contains(id, appGroupId: appGroupId) { return }
        // Without an App Group there is no marker: the in-process list keeps it to once per notification id, even
        // when the same id arrives under another request id.
        lock.lock()
        let alreadyReported = reportedReceived.contains(id)
        lock.unlock()
        if alreadyReported { return }
        do {
            rememberReported(id)
            try eventSink.trackReceived(id)
        } catch {
            EspressoLog.error("reporting received failed: \(EspressoLog.describe(error))")
            onError?(error)
        }
    }

    /// Notes that `received` was reported for `id` by this process, and leaves the marker when there is an App Group, so
    /// a tap in a later launch does not report it again.
    private func rememberReported(_ id: UInt) {
        lock.lock()
        if !reportedReceived.contains(id) {
            reportedReceived.append(id)
            if reportedReceived.count > Self.reportedReceivedLimit { reportedReceived.removeFirst() }
        }
        lock.unlock()
        if let appGroupId { ReceivedMarkers.record(id, appGroupId: appGroupId) }
    }

    /// Third fallback: whether `received` was reported for `id` by the extension (its marker) or by
    /// this process (the foreground fallback).
    private func receivedWasReported(_ id: UInt) -> Bool {
        lock.lock()
        let reported = reportedReceived.contains(id)
        lock.unlock()
        if reported { return true }
        if let appGroupId { return ReceivedMarkers.contains(id, appGroupId: appGroupId) }
        return false
    }

    /// Backward-compatible overload without `userInfo` — uses an empty userInfo so
    /// `threadIdentifier` falls back to `NSEHelpers.defaultThreadIdentifier`.
    ///
    /// Hosts that already call `handleWillPresent(requestId:completion:)` and do not need
    /// thread-identifier grouping continue to work unchanged. New callers should prefer the
    /// `handleWillPresent(requestId:userInfo:completion:)` overload.
    ///
    /// See the primary overload above.
    public func handleWillPresent(
        requestId: String,
        completion: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        handleWillPresent(requestId: requestId, userInfo: [:]) { options, _ in
            completion(options)
        }
    }

    // MARK: - handleNotificationResponse (host-delegation helper)

    /// Core `didReceive` logic, exposed so a host that already owns the
    /// `UNUserNotificationCenterDelegate` conformance can forward into this adapter.
    ///
    /// Routes by `actionIdentifier`:
    ///   - `UNNotificationDefaultActionIdentifier` → `trackOpen`
    ///   - `UNNotificationDismissActionIdentifier` → `trackDismissed` (explicit dismiss only)
    ///   - anything else (a custom action identifier)  → `trackClick(action:)`
    ///
    /// The response is a tap on a message of Espresso Notify only when `NotificationID.espressoTap`
    /// reads `userInfo["notificationId"]` (the only key) as a string of 1 to 15 digits with no
    /// leading zero or a whole number up to 2^53 - 1 — `userInfo` is attacker-influenced, so no
    /// force-unwrap / force-cast is used.
    /// When there is no such id (a local notification, a push of another sender), nothing happens:
    /// no track call, no router call, no handler and no link, but `completionHandler` is still invoked.
    ///
    /// `routeDeepLink` is invoked for non-dismiss actions only — routing a deep link when the user
    /// explicitly clears a notification (UNNotificationDismissActionIdentifier) is semantically
    /// wrong. A host that installs a real deep-link router must not receive spurious calls on dismiss.
    ///
    /// Wrapped in `do/catch` — `completionHandler` is invoked unconditionally, including
    /// from the catch path, so a throwing sink/router never drops the notification response ack.
    public func handleNotificationResponse(
        actionIdentifier: String,
        userInfo: [AnyHashable: Any],
        completionHandler: @escaping () -> Void
    ) {
        handleNotificationResponse(
            requestId: nil,
            actionIdentifier: actionIdentifier,
            userInfo: userInfo,
            userText: nil,
            completionHandler: completionHandler
        )
    }

    /// The same as the public form, with the identifier of the notification request. A response
    /// whose (request id, action) pair was already handled is acknowledged and nothing else.
    func handleNotificationResponse(
        requestId: String?,
        actionIdentifier: String,
        userInfo: [AnyHashable: Any],
        userText: String? = nil,
        completionHandler: @escaping () -> Void
    ) {
        // Only a response whose data carries the id of Espresso Notify is a tap on one of its messages. A local
        // notification of the app or a push of another sender is acknowledged and nothing else: no tracking, no host router,
        // no handler of onNotificationOpened and no allow-listed link.
        guard NotificationID.espressoTap(from: userInfo) != nil else {
            completionHandler()
            return
        }
        if let requestId, !markHandled(requestId: requestId, actionIdentifier: actionIdentifier) {
            completionHandler()
            return
        }
        do {
            if let notificationId = Self.extractNotificationId(from: userInfo) {
                switch actionIdentifier {
                case UNNotificationDefaultActionIdentifier:
                    // Nothing reported `received` for this id (no marker, no foreground report), so the
                    // funnel gets it first, then `opened`.
                    if !receivedWasReported(notificationId) {
                        rememberReported(notificationId)
                        try eventSink.trackReceivedImplicit(notificationId)
                    }
                    try eventSink.trackOpen(notificationId)
                case UNNotificationDismissActionIdentifier:
                    try eventSink.trackDismissed(notificationId)
                default:
                    try eventSink.trackClick(notificationId, action: actionIdentifier)
                }
            }
            // routeDeepLink is intentionally skipped for dismiss: the user rejected the
            // notification. Only route for tap (default) and custom action identifiers.
            if actionIdentifier != UNNotificationDismissActionIdentifier {
                try deepLinkRouter.routeDeepLink(userInfo)
            }
        } catch {
            // Never propagate into the OS callback — report for diagnostics only.
            EspressoLog.error("handling a notification response failed: \(EspressoLog.describe(error))")
            onError?(error)
        }
        // After the tracking: the app's handlers and the allow-listed link. A dismissal
        // is not a tap and reaches no handler.
        if actionIdentifier != UNNotificationDismissActionIdentifier {
            badgeOnOpen.clear()
            opening?.opened(NotificationOpenDispatcher.event(
                actionIdentifier: actionIdentifier,
                defaultActionIdentifier: UNNotificationDefaultActionIdentifier,
                userInfo: userInfo,
                userText: userText
            ))
        }
        // Completion is ALWAYS called, success or failure — an un-acked notification
        // response can leave the system waiting / the notification considered undelivered.
        completionHandler()
    }

    /// Records a response; `false` when it was recorded before.
    private func markHandled(requestId: String, actionIdentifier: String) -> Bool {
        let key = "\(requestId)|\(actionIdentifier)"
        lock.lock()
        defer { lock.unlock() }
        if handledResponses.contains(key) { return false }
        handledResponses.append(key)
        if handledResponses.count > Self.handledResponsesLimit { handledResponses.removeFirst() }
        return true
    }

    // MARK: - notificationId extraction

    /// Extract the notification id from `userInfo` for the track call of a response that already passed
    /// `NotificationID.espressoTap`, so the id is the one of the key `notificationId`. The reader is the wider
    /// `NotificationID.parse(from:)` that the service extension also uses (it still knows the snake_case key). Returns
    /// `nil` (rather than crashing) when there is no usable id — `userInfo` is server-controlled.
    static func extractNotificationId(from userInfo: [AnyHashable: Any]) -> UInt? {
        NotificationID.parse(from: userInfo)
    }

    // MARK: - grouping / collapse-id extraction

    /// Extract a grouping identifier from notification `userInfo`.
    ///
    /// Prefers `threadIdentifier` (the native iOS grouping key, typically mirrored into
    /// `userInfo` by the host or read from `UNNotification.request.content.threadIdentifier`
    /// by callers that have access to the real object) and falls back to `apns-collapse-id`
    /// (APNs's de-dup/replace key) when no thread identifier is present. Returns `nil` when
    /// neither is present.
    static func extractGroupId(from userInfo: [AnyHashable: Any]) -> String? {
        if let threadId = userInfo["threadIdentifier"] as? String {
            return threadId
        }
        if let collapseId = userInfo["apns-collapse-id"] as? String {
            return collapseId
        }
        return nil
    }

    // MARK: - Cold-start

    /// Capture a cold-start remote-notification payload from `launchOptions`.
    ///
    /// Call from `application(_:didFinishLaunchingWithOptions:)` with the launch options
    /// re-keyed into `EspressoLaunchOptionsKey` (see `EspressoNotify.handleColdStart(_:)` for the
    /// UIKit-facing convenience that does this re-keying for host apps).
    ///
    /// Sets `pendingColdStart` when `launchOptions[.remoteNotification]` is present and is a
    /// `[AnyHashable: Any]` dictionary; leaves it `nil` otherwise (nil launchOptions, missing
    /// key, or unexpected value type).
    func handleColdStart(launchOptions: [EspressoLaunchOptionsKey: Any]?) {
        let info = launchOptions?[.remoteNotification] as? [AnyHashable: Any]
        lock.lock()
        _pendingColdStart = info
        lock.unlock()
    }
}

// MARK: - BadgeOnOpen

/// The delivered notifications of the app, seen through the two calls the SDK needs.
protocol DeliveredNotificationCenter: Sendable {
    /// The delivered notifications as (request identifier, userInfo).
    func delivered() async -> [(identifier: String, userInfo: [AnyHashable: Any])]
    func remove(identifiers: [String])
}

/// Production conformance over `UNUserNotificationCenter.current()`.
final class LiveDeliveredNotificationCenter: DeliveredNotificationCenter, @unchecked Sendable {
    static let shared = LiveDeliveredNotificationCenter()
    private init() {}

    func delivered() async -> [(identifier: String, userInfo: [AnyHashable: Any])] {
        await UNUserNotificationCenter.current().deliveredNotifications().map {
            ($0.request.identifier, $0.request.content.userInfo)
        }
    }

    func remove(identifiers: [String]) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}

/// Clears the badge when the app becomes active or the user opens a notification of Espresso Notify, and, with
/// `clearNotifications`, removes the delivered notifications that carry an Espresso Notify id. A notification of the
/// host (no such id) is never removed.
final class BadgeOnOpen: @unchecked Sendable {
    private let clearBadge: Bool
    private let clearNotifications: Bool
    private let badge: any BadgeSettable
    private let center: any DeliveredNotificationCenter
    private let appGroupId: String?
    private let lock = NSLock()
    private var last: Task<Void, Never>?

    init(
        clearBadge: Bool = true,
        clearNotifications: Bool = false,
        badge: any BadgeSettable = LiveBadgeCenter.shared,
        center: any DeliveredNotificationCenter = LiveDeliveredNotificationCenter.shared,
        appGroupId: String? = nil
    ) {
        self.appGroupId = appGroupId
        self.clearBadge = clearBadge
        self.clearNotifications = clearNotifications
        self.badge = badge
        self.center = center
    }

    /// Runs the clearing without blocking the caller (an OS callback).
    func clear() {
        guard clearBadge || clearNotifications else { return }
        let task = Task { [self] in await run() }
        lock.withLock { last = task }
    }

    /// Waits for the clearing started by the last ``clear()`` (tests).
    func waitIdle() async {
        let task = lock.withLock { last }
        await task?.value
    }

    private func run() async {
        if clearBadge { await EspressoNotify.setBadgeCount(0, badgeCenter: badge, appGroupId: appGroupId) }
        if clearNotifications {
            let ids = await center.delivered()
                .filter { NotificationID.espressoTap(from: $0.userInfo) != nil }
                .map(\.identifier)
            if !ids.isEmpty { center.remove(identifiers: ids) }
        }
    }
}
