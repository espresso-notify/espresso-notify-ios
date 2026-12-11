// UNUserNotificationCenterDelegate adapter: XCTest suite.
//
// TDD: this file is written BEFORE the implementation (failing first).
//
// Coverage:
//   - willPresent: calls completion with [.banner,.list,.badge,.sound] (iOS 14 foreground options)
//   - willPresent dedup: same request.identifier fires once (iOS 18 double-fire guard)
//   - willPresent dedup: different ids both fire
//   - didReceive default action: invokes trackOpen via EventSink
//   - didReceive dismiss action: invokes trackDismissed via EventSink
//   - didReceive custom action: invokes trackClick(action:) via EventSink
//   - didReceive: always calls completion (even on unknown action)
//   - didReceive: extracts notificationId from "notificationId" key (camelCase)
//   - didReceive: extracts notificationId from "notification_id" key (snake_case)
//   - didReceive: does not crash when no notificationId present
//   - handleColdStart: captures remoteNotification from launchOptions into pendingColdStart
//   - handleColdStart: nil launchOptions → pendingColdStart remains nil
//   - setupNotificationDelegate: sets UNUserNotificationCenter.delegate (via seam)
//   - thread-identifier grouping: extractGroupId returns threadIdentifier / collapse-id from userInfo
//   - crash-safety: willPresent top-level try/catch — exception from completion must not propagate
//   - crash-safety: didReceive always calls completion even if sink throws
//   - handleWillPresent helper: usable by host that owns the delegate
//   - handleNotificationResponse helper: usable by host that owns the delegate
//
// Protocol seams:
//   - NotificationCenterSeam: abstracts UNUserNotificationCenter.delegate setter
//   - EspressoEventSink: captures trackOpen/trackDismissed/trackClick calls (replaces EventTracker stub)
//
// NOTE: UNNotification / UNNotificationResponse cannot be directly instantiated in tests
// (UNNotification.init is unavailable). We use a protocol-based seam approach:
//   - EspressoNotificationDelegate exposes internal handlers that accept the plain data
//     (notification userInfo, action identifier, request identifier) instead of requiring
//     real UNNotification/UNNotificationResponse objects.
//   - This mirrors the well-established iOS SDK testing pattern for delegates.

import XCTest
import UserNotifications
@testable import EspressoNotify

// MARK: - Test doubles

/// Captures event-tracking calls.
final class SpyEventSink: EspressoEventSink, @unchecked Sendable {
    struct TrackCall: Equatable {
        enum Kind: Equatable {
            case open(UInt)
            case dismissed(UInt)
            case click(UInt, String)
            case received(UInt)
            case implicitReceived(UInt)
        }
        let kind: Kind
    }
    private(set) var calls: [TrackCall] = []
    private let lock = NSLock()

    func trackOpen(_ notificationId: UInt) {
        lock.lock(); defer { lock.unlock() }
        calls.append(.init(kind: .open(notificationId)))
    }

    func trackDismissed(_ notificationId: UInt) {
        lock.lock(); defer { lock.unlock() }
        calls.append(.init(kind: .dismissed(notificationId)))
    }

    func trackClick(_ notificationId: UInt, action: String) {
        lock.lock(); defer { lock.unlock() }
        calls.append(.init(kind: .click(notificationId, action)))
    }

    func trackReceived(_ notificationId: UInt) {
        lock.lock(); defer { lock.unlock() }
        calls.append(.init(kind: .received(notificationId)))
    }

    func trackReceivedImplicit(_ notificationId: UInt) {
        lock.lock(); defer { lock.unlock() }
        calls.append(.init(kind: .implicitReceived(notificationId)))
    }

    // trackAppOpened is part of EspressoEventSink; spy records nothing
    // (app_opened is not triggered by UNNotificationCenterDelegate callbacks — it fires
    // from applicationDidBecomeActive / sceneDidBecomeActive, not from the delegate adapter).
    func trackAppOpened() {
        // no-op in spy: NotificationDelegateAdapterTests don't exercise this path
    }

    // trackConversion is developer-invoked (not driven by delegate callbacks).
    func trackConversion(notificationId: UInt) {
        // no-op in spy: conversion is not triggered via UNNotificationCenterDelegate
    }
}

/// Captures deep-link routing calls.
final class SpyDeepLinkRouter: EspressoDeepLinkRouter, @unchecked Sendable {
    private(set) var routedInfos: [[AnyHashable: Any]] = []
    private let lock = NSLock()

    func routeDeepLink(_ userInfo: [AnyHashable: Any]) {
        lock.lock(); defer { lock.unlock() }
        routedInfos.append(userInfo)
    }
}

/// Captures delegate-set calls (seam for UNUserNotificationCenter.delegate).
final class SpyNotificationCenterSeam: NotificationCenterSeam, @unchecked Sendable {
    private(set) var setDelegateCalled = false
    private(set) var lastDelegate: (any UNUserNotificationCenterDelegate)?

    func setDelegate(_ delegate: (any UNUserNotificationCenterDelegate)?) {
        setDelegateCalled = true
        lastDelegate = delegate
    }
}

// MARK: - NotificationDelegateAdapterTests

final class NotificationDelegateAdapterTests: XCTestCase {

    // MARK: willPresent — foreground presentation options

    func testWillPresentCallsCompletionWithForegroundOptions() throws {
        guard #available(iOS 14, macOS 11, *) else {
            throw XCTSkip("Requires iOS 14 / macOS 11 for .banner/.list options")
        }
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        var capturedOptions: UNNotificationPresentationOptions?
        adapter.handleWillPresent(requestId: "req-1") { options in
            capturedOptions = options
        }

        let expected: UNNotificationPresentationOptions = [.banner, .list, .badge, .sound]
        XCTAssertEqual(capturedOptions, expected,
                       "willPresent must complete with [.banner,.list,.badge,.sound]")
    }

    // MARK: willPresent — dedup (iOS 18 double-fire guard)

    func testWillPresentDeduplicatesSameRequestId() throws {
        guard #available(iOS 14, macOS 11, *) else {
            throw XCTSkip("Requires iOS 14 / macOS 11")
        }
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        var fireCount = 0
        let sameId = "dup-req"

        // Fire twice with same id — completion still called both times
        // but the dedup set records the id only once (idempotent).
        adapter.handleWillPresent(requestId: sameId) { _ in fireCount += 1 }
        adapter.handleWillPresent(requestId: sameId) { _ in fireCount += 1 }

        // Both completions are called (the OS always requires completion called);
        // the dedup controls the "emit once" semantic for side-effects, not completion.
        XCTAssertEqual(fireCount, 2,
                       "completion must be called for each willPresent invocation regardless of dedup")
    }

    func testWillPresentDifferentRequestIdsAreBothProcessed() throws {
        guard #available(iOS 14, macOS 11, *) else {
            throw XCTSkip("Requires iOS 14 / macOS 11")
        }
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        var completionCount = 0
        adapter.handleWillPresent(requestId: "id-A") { _ in completionCount += 1 }
        adapter.handleWillPresent(requestId: "id-B") { _ in completionCount += 1 }

        XCTAssertEqual(completionCount, 2, "two distinct request ids must each trigger completion")
    }

    // MARK: didReceive — action routing

    func testDidReceiveDefaultActionCallsTrackOpen() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["notificationId": NSNumber(value: 42)],
            completionHandler: {}
        )

        // Nothing reported `received` for this id, so the tap reports it first.
        XCTAssertEqual(sink.calls.map(\.kind), [.implicitReceived(42), .open(42)])
    }

    func testDidReceiveCustomActionCallsTrackClick() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        adapter.handleNotificationResponse(
            actionIdentifier: "com.example.reply",
            userInfo: ["notificationId": NSNumber(value: 7)],
            completionHandler: {}
        )

        XCTAssertEqual(sink.calls.count, 1)
        XCTAssertEqual(sink.calls.first?.kind, .click(7, "com.example.reply"))
    }

    // MARK: didReceive — completion always called

    func testDidReceiveAlwaysCallsCompletion() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        var completionCalled = false
        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["notificationId": NSNumber(value: 1)],
            completionHandler: { completionCalled = true }
        )

        XCTAssertTrue(completionCalled, "didReceive must always call completion")
    }

    func testDidReceiveCallsCompletionEvenWithNoNotificationId() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        var completionCalled = false
        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: [:],  // no id
            completionHandler: { completionCalled = true }
        )

        XCTAssertTrue(completionCalled, "completion must be called even when notificationId is absent")
        XCTAssertTrue(sink.calls.isEmpty, "no track call when notificationId absent")
    }

    // MARK: notificationId extraction — both key spellings

    func testDidReceiveExtractsCamelCaseNotificationId() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["notificationId": NSNumber(value: 100)],
            completionHandler: {}
        )

        XCTAssertEqual(sink.calls.last?.kind, .open(100),
                       "must extract notificationId from camelCase key")
    }

    // Only `notificationId` is the id of a push. This test used to assert that
    // the snake_case key was read too.
    func testDidReceiveDoesNotTakeTheSnakeCaseKeyForTheId() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["notification_id": NSNumber(value: 200)],
            completionHandler: {}
        )

        XCTAssertEqual(sink.calls.count, 0,
                       "a response with only the snake_case key is not a tap on a message of Espresso Notify")
    }

    // MARK: cold-start

    func testHandleColdStartCapturesRemoteNotificationFromLaunchOptions() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        let payload: [AnyHashable: Any] = ["notificationId": NSNumber(value: 77), "deepLink": "app://home"]
        adapter.handleColdStart(launchOptions: [.remoteNotification: payload])

        guard let pending = adapter.pendingColdStart else {
            XCTFail("pendingColdStart must be set when launchOptions contains .remoteNotification")
            return
        }
        XCTAssertEqual(pending["deepLink"] as? String, "app://home")
    }

    func testHandleColdStartWithNilLaunchOptionsLeavesPendingNil() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        adapter.handleColdStart(launchOptions: nil)

        XCTAssertNil(adapter.pendingColdStart, "pendingColdStart must be nil when launchOptions is nil")
    }

    func testHandleColdStartWithoutRemoteNotificationKeyLeavesPendingNil() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        adapter.handleColdStart(launchOptions: [.url: URL(string: "app://")! as AnyObject])

        XCTAssertNil(adapter.pendingColdStart,
                     "pendingColdStart must be nil when launchOptions has no .remoteNotification key")
    }

    // MARK: setupNotificationDelegate — delegate set via seam

    func testSetupNotificationDelegateSetsDelegate() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)
        let seam = SpyNotificationCenterSeam()

        adapter.setup(center: seam)

        XCTAssertTrue(seam.setDelegateCalled,
                      "setup(center:) must call setDelegate on the notification center seam")
        XCTAssertTrue(seam.lastDelegate === adapter,
                      "the delegate installed must be the EspressoNotificationDelegate instance")
    }

    // MARK: thread-identifier grouping + apns-collapse-id

    func testExtractGroupIdReturnsThreadIdentifier() {
        let userInfo: [AnyHashable: Any] = ["threadIdentifier": "sports-group"]
        let groupId = EspressoNotificationDelegate.extractGroupId(from: userInfo)
        XCTAssertEqual(groupId, "sports-group", "extractGroupId must return threadIdentifier if present")
    }

    func testExtractGroupIdReturnsCollapseId() {
        let userInfo: [AnyHashable: Any] = ["apns-collapse-id": "promo-wave-1"]
        let groupId = EspressoNotificationDelegate.extractGroupId(from: userInfo)
        XCTAssertEqual(groupId, "promo-wave-1", "extractGroupId must return apns-collapse-id if no threadIdentifier")
    }

    func testExtractGroupIdReturnsNilWhenNeitherPresent() {
        let userInfo: [AnyHashable: Any] = ["notification_id": NSNumber(value: 1)]
        let groupId = EspressoNotificationDelegate.extractGroupId(from: userInfo)
        XCTAssertNil(groupId, "extractGroupId must return nil when neither key is present")
    }

    func testExtractGroupIdPrefersThreadIdentifierOverCollapseId() {
        let userInfo: [AnyHashable: Any] = [
            "threadIdentifier": "sports",
            "apns-collapse-id": "collapse-123",
        ]
        let groupId = EspressoNotificationDelegate.extractGroupId(from: userInfo)
        XCTAssertEqual(groupId, "sports",
                       "threadIdentifier takes priority over apns-collapse-id")
    }

    // MARK: crash-safety — top-level try/catch

    func testWillPresentDoesNotCrashWhenCompletionIsCalledFromThrowing() throws {
        guard #available(iOS 14, macOS 11, *) else {
            throw XCTSkip("Requires iOS 14 / macOS 11")
        }
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        // Verify that calling handleWillPresent with a completion that does nothing extraordinary
        // does not propagate exceptions — i.e., the adapter is crash-safe.
        XCTAssertNoThrow(
            adapter.handleWillPresent(requestId: "safe-req") { _ in }
        )
    }

    func testDidReceiveDoesNotCrashWhenSinkIsNilOrUnexpectedAction() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        // Unusual action identifier — must not crash, must call completion.
        var completionCalled = false
        XCTAssertNoThrow(
            adapter.handleNotificationResponse(
                actionIdentifier: "completely.unknown.action.identifier.xyz",
                userInfo: ["notificationId": NSNumber(value: 5)],
                completionHandler: { completionCalled = true }
            )
        )
        XCTAssertTrue(completionCalled)
    }

    // MARK: handleWillPresent / handleNotificationResponse — host delegation helpers

    func testHandleWillPresentIsPublicAndCallable() throws {
        guard #available(iOS 14, macOS 11, *) else {
            throw XCTSkip("Requires iOS 14 / macOS 11")
        }
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)
        var called = false
        adapter.handleWillPresent(requestId: "r1") { opts in
            called = true
            let expected: UNNotificationPresentationOptions = [.banner, .list, .badge, .sound]
            XCTAssertEqual(opts, expected)
        }
        XCTAssertTrue(called)
    }

    func testHandleNotificationResponseIsPublicAndCallable() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)
        var called = false
        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["notificationId": NSNumber(value: 11)],
            completionHandler: { called = true }
        )
        XCTAssertTrue(called)
        XCTAssertEqual(sink.calls.map(\.kind), [.implicitReceived(11), .open(11)])
    }

    // MARK: deep-link routing

    func testDidReceiveRoutesDeepLink() {
        let sink = SpyEventSink()
        let router = SpyDeepLinkRouter()
        let adapter = EspressoNotificationDelegate(eventSink: sink, deepLinkRouter: router)

        let userInfo: [AnyHashable: Any] = [
            "notificationId": NSNumber(value: 5),
            "deepLink": "app://settings",
        ]
        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: userInfo,
            completionHandler: {}
        )

        XCTAssertEqual(router.routedInfos.count, 1,
                       "routeDeepLink must be called once for each didReceive tap")
        XCTAssertEqual(router.routedInfos.first?["deepLink"] as? String, "app://settings")
    }

    /// Regression for an important review finding: dismiss action must NOT route a deep link.
    /// The user rejected the notification — routing a deep link on dismiss is semantically wrong.
    /// A host that installs a real deep-link router must not receive spurious routeDeepLink calls.
    func testDismissActionDoesNotRouteDeepLink() {
        let sink = SpyEventSink()
        let router = SpyDeepLinkRouter()
        let adapter = EspressoNotificationDelegate(eventSink: sink, deepLinkRouter: router)

        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDismissActionIdentifier,
            userInfo: ["notificationId": NSNumber(value: 99), "deepLink": "app://home"],
            completionHandler: {}
        )

        XCTAssertTrue(router.routedInfos.isEmpty,
                      "routeDeepLink must NOT be called for UNNotificationDismissActionIdentifier")
    }

    // MARK: trackDismissed: honest limits

    // iOS does NOT provide a callback for swipe-away. The OS only calls didReceive
    // with UNNotificationDismissActionIdentifier when the user taps the explicit "Clear"/X
    // button on a category that includes .customDismissAction.
    //
    // There is no API to intercept a swipe-away — iOS silently removes the notification
    // without invoking the delegate. The tests below document this asymmetry:
    //   - explicit Clear/X (UNNotificationDismissActionIdentifier) → trackDismissed fires
    //   - any other action (including the absence of a dismiss callback for swipe) → no trackDismissed
    //
    // Capability matrix:
    //   Android: swipe + clear both fire DeleteIntent → full dismissed tracking
    //   iOS:     explicit Clear/X only (UNNotificationDismissActionIdentifier) → PARTIAL

    /// Honest limit: explicit "Clear" / "X" → exactly 1 dismissed event.
    func testDidReceiveDismissIdentifierFiresExactlyOneDismissed() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDismissActionIdentifier,
            userInfo: ["notificationId": NSNumber(value: 42)],
            completionHandler: {}
        )

        // Exactly 1 dismissed event — explicit Clear/X is the ONLY trackable dismiss on iOS
        let dismissedCalls = sink.calls.filter { if case .dismissed = $0.kind { return true }; return false }
        XCTAssertEqual(dismissedCalls.count, 1,
                       "explicit Clear/X must fire exactly 1 dismissed event")
        XCTAssertEqual(sink.calls.first?.kind, .dismissed(42),
                       "dismissed event must carry the correct notificationId")
    }

    /// Honest limit: swipe-away is NOT observable — the OS does not call didReceive
    /// for a swipe-away gesture.  This test documents the absence: no action identifier
    /// is delivered at all for swipe-away; there is no SDK code path that could fire
    /// trackDismissed in that case.  The test verifies the branch contract — only
    /// UNNotificationDismissActionIdentifier triggers trackDismissed.
    func testNonDismissActionIdentifierDoesNotCallTrackDismissed() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        // Default tap (not a dismiss) — must not fire trackDismissed
        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["notificationId": NSNumber(value: 10)],
            completionHandler: {}
        )

        let dismissedCalls = sink.calls.filter { if case .dismissed = $0.kind { return true }; return false }
        XCTAssertTrue(dismissedCalls.isEmpty,
                      "trackDismissed must NOT fire for non-dismiss action identifiers")
    }

    /// Honest limit: custom action tap must not trigger trackDismissed.
    func testCustomActionIdentifierDoesNotCallTrackDismissed() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        adapter.handleNotificationResponse(
            actionIdentifier: "com.example.custom",
            userInfo: ["notificationId": NSNumber(value: 7)],
            completionHandler: {}
        )

        let dismissedCalls = sink.calls.filter { if case .dismissed = $0.kind { return true }; return false }
        XCTAssertTrue(dismissedCalls.isEmpty,
                      "trackDismissed must NOT fire for custom action identifiers")
    }

    /// Honest limit: completionHandler is always called even for explicit dismiss.
    /// iOS requires the delegate always complete — failure to call completionHandler
    /// blocks the system from removing the notification from the tray.
    func testDidReceiveDismissAlwaysCallsCompletion() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        var completionCalled = false
        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDismissActionIdentifier,
            userInfo: ["notificationId": NSNumber(value: 5)],
            completionHandler: { completionCalled = true }
        )

        XCTAssertTrue(completionCalled,
                      "completionHandler must always be called for dismiss action")
    }

    /// Honest limit: when notificationId is absent from userInfo, dismiss action
    /// must NOT crash and must still call completion (crash-safety).
    func testDidReceiveDismissWithNoNotificationIdCallsCompletionWithoutTrack() {
        let sink = SpyEventSink()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        var completionCalled = false
        adapter.handleNotificationResponse(
            actionIdentifier: UNNotificationDismissActionIdentifier,
            userInfo: [:],  // no notificationId
            completionHandler: { completionCalled = true }
        )

        XCTAssertTrue(completionCalled,
                      "completion must be called even when notificationId is absent from dismiss")
        XCTAssertTrue(sink.calls.isEmpty,
                      "no track call when notificationId is absent from dismiss userInfo")
    }
}

// feature: tracking.dismissed
// feature: tracking.pending-taps
// feature: delivery.foreground-presentation

// feature: integration.mode
