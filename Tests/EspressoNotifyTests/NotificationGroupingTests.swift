// iOS Grouping & Badge: TDD test suite.
//
// Written BEFORE implementation (TDD — tests fail first, pass after production code is added).
//
// Coverage:
//   - threadIdentifier is set from payload "thread_id" key via parseThreadId
//   - threadIdentifier defaults to "com.espresso.notify.default" when "thread_id" is absent
//   - apns-collapse-id is documented (comment test — verify NotificationCenterDelegateAdapter
//     sets threadIdentifier in willPresent via the handleWillPresent(requestId:userInfo:) overload)
//   - NSEHelpers.parseThreadId returns thread_id value when present
//   - NSEHelpers.parseThreadId returns nil when absent
//   - NSEHelpers.parseThreadId returns nil for non-string values
//   - badge strategy — shouldMutateBadge still returns false when aps.badge is set (regression)
//   - badge strategy — shouldMutateBadge returns true when aps.badge absent (regression)
//   - willPresent(requestId:userInfo:) sets threadIdentifier to thread_id from payload
//   - willPresent(requestId:userInfo:) sets threadIdentifier to default when thread_id absent

import XCTest
import UserNotifications
@testable import EspressoNotify

// MARK: - NotificationGroupingTests

final class NotificationGroupingTests: XCTestCase {

    // MARK: parseThreadId returns thread_id string from userInfo

    func testParseThreadId_returnsValueWhenPresent() {
        let userInfo: [AnyHashable: Any] = ["thread_id": "sports-thread"]
        let threadId = NSEHelpers.parseThreadId(from: userInfo)
        XCTAssertEqual(threadId, "sports-thread",
                       "NG-1: parseThreadId must return the thread_id string when present")
    }

    // MARK: parseThreadId returns nil when "thread_id" is absent

    func testParseThreadId_returnsNilWhenAbsent() {
        let userInfo: [AnyHashable: Any] = ["notificationId": NSNumber(value: 42)]
        let threadId = NSEHelpers.parseThreadId(from: userInfo)
        XCTAssertNil(threadId,
                     "NG-2: parseThreadId must return nil when thread_id key is absent")
    }

    // MARK: parseThreadId returns nil for non-string value

    func testParseThreadId_returnsNilForNonStringValue() {
        let userInfo: [AnyHashable: Any] = ["thread_id": NSNumber(value: 999)]
        let threadId = NSEHelpers.parseThreadId(from: userInfo)
        XCTAssertNil(threadId,
                     "NG-3: parseThreadId must return nil when thread_id value is not a String")
    }

    // MARK: parseThreadId returns nil for empty string

    func testParseThreadId_returnsNilForEmptyString() {
        let userInfo: [AnyHashable: Any] = ["thread_id": ""]
        let threadId = NSEHelpers.parseThreadId(from: userInfo)
        XCTAssertNil(threadId,
                     "NG-4: parseThreadId must return nil for an empty thread_id string")
    }

    // MARK: resolveThreadIdentifier returns thread_id when present

    func testResolveThreadIdentifier_returnsPayloadValue() {
        let userInfo: [AnyHashable: Any] = ["thread_id": "chat-42"]
        let result = NSEHelpers.resolveThreadIdentifier(from: userInfo)
        XCTAssertEqual(result, "chat-42",
                       "NG-5: resolveThreadIdentifier must return thread_id when present")
    }

    // MARK: resolveThreadIdentifier falls back to default when thread_id absent

    func testResolveThreadIdentifier_fallsBackToDefaultWhenAbsent() {
        let userInfo: [AnyHashable: Any] = ["notificationId": NSNumber(value: 1)]
        let result = NSEHelpers.resolveThreadIdentifier(from: userInfo)
        XCTAssertEqual(result, NSEHelpers.defaultThreadIdentifier,
                       "NG-6: resolveThreadIdentifier must return the default when thread_id is absent")
    }

    // MARK: defaultThreadIdentifier constant has correct value

    func testDefaultThreadIdentifierConstant() {
        XCTAssertEqual(NSEHelpers.defaultThreadIdentifier, "com.espresso.notify.default",
                       "NG-7: defaultThreadIdentifier must equal 'com.espresso.notify.default'")
    }

    // MARK: badge strategy regression — shouldMutateBadge false when aps.badge set

    func testShouldMutateBadge_falseWhenBadgeAlreadySet() {
        let aps: [String: Any] = ["badge": NSNumber(value: 5)]
        XCTAssertFalse(NSEHelpers.shouldMutateBadge(apsPayload: aps),
                       "NG-8: shouldMutateBadge must return false when aps.badge is already set (server-managed badge)")
    }

    // MARK: badge strategy regression — shouldMutateBadge true when aps.badge absent

    func testShouldMutateBadge_trueWhenBadgeAbsent() {
        let aps: [String: Any] = ["alert": "Hello"]
        XCTAssertTrue(NSEHelpers.shouldMutateBadge(apsPayload: aps),
                      "NG-9: shouldMutateBadge must return true when aps.badge is absent")
    }

    // MARK: EspressoNotificationDelegate.willPresent sets threadIdentifier from thread_id

    /// Verifies that handleWillPresent(requestId:userInfo:completion:) resolves the
    /// threadIdentifier from the supplied userInfo and passes it back via the completion.
    func testHandleWillPresent_setsThreadIdentifierFromPayload() throws {
        guard #available(iOS 14, macOS 11, *) else {
            throw XCTSkip("Requires iOS 14 / macOS 11 for .banner/.list presentation options")
        }
        let sink = SpyEventSinkGrouping()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        let userInfo: [AnyHashable: Any] = ["thread_id": "promo-campaign"]
        var capturedThreadId: String?
        adapter.handleWillPresent(requestId: "req-1", userInfo: userInfo) { _, threadId in
            capturedThreadId = threadId
        }

        XCTAssertEqual(capturedThreadId, "promo-campaign",
                       "NG-10: handleWillPresent must resolve threadIdentifier from thread_id in userInfo")
    }

    // MARK: EspressoNotificationDelegate.willPresent defaults threadIdentifier when absent

    func testHandleWillPresent_defaultsThreadIdentifierWhenAbsent() throws {
        guard #available(iOS 14, macOS 11, *) else {
            throw XCTSkip("Requires iOS 14 / macOS 11")
        }
        let sink = SpyEventSinkGrouping()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        var capturedThreadId: String?
        adapter.handleWillPresent(requestId: "req-2", userInfo: [:]) { _, threadId in
            capturedThreadId = threadId
        }

        XCTAssertEqual(capturedThreadId, NSEHelpers.defaultThreadIdentifier,
                       "NG-11: handleWillPresent must default threadIdentifier to 'com.espresso.notify.default'")
    }

    // MARK: backward-compat — old handleWillPresent(requestId:completion:) still works

    func testHandleWillPresent_legacyOverloadStillCallsCompletion() throws {
        guard #available(iOS 14, macOS 11, *) else {
            throw XCTSkip("Requires iOS 14 / macOS 11")
        }
        let sink = SpyEventSinkGrouping()
        let adapter = EspressoNotificationDelegate(eventSink: sink)

        var called = false
        adapter.handleWillPresent(requestId: "req-old") { _ in
            called = true
        }

        XCTAssertTrue(called,
                      "NG-12: legacy handleWillPresent(requestId:completion:) must still call completion")
    }
}

// MARK: - SpyEventSinkGrouping (local test double)

/// Minimal EspressoEventSink spy for grouping tests.
/// Keeps grouping tests self-contained (no dependency on the spy in NotificationDelegateAdapterTests).
final class SpyEventSinkGrouping: EspressoEventSink, @unchecked Sendable {
    func trackOpen(_ notificationId: UInt) {}
    func trackDismissed(_ notificationId: UInt) {}
    func trackClick(_ notificationId: UInt, action: String) {}
    func trackReceived(_ notificationId: UInt) {}
    func trackAppOpened() {}
    func trackConversion(notificationId: UInt) {}
}
