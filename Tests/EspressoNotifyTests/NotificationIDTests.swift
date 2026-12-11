// The notification id arrives as a string or a number, and a
// tap, an action button or a dismissal is reported once.
//
// The ids come from the contract fixtures (apns_*.json: `"notificationId": "8123"`, a string,
// as the backend sends it), never from a hand-written payload that shares the SDK's own
// assumption. The old tests fed numbers only, which is how the bug passed CI.

import XCTest
import UserNotifications
@testable import EspressoNotify

final class NotificationIDTests: XCTestCase {

    private static let fixtureNames = ["apns_image.json", "apns_category_thread.json", "apns_silent.json"]

    private func userInfo(_ fixture: String) throws -> [AnyHashable: Any] {
        try ContractFixtures.object(fixture)
    }

    // MARK: - The parser

    func testFixtureStringIdIsRead() throws {
        for name in Self.fixtureNames {
            let info = try userInfo(name)
            XCTAssertEqual(info["notificationId"] as? String, "8123", "\(name) must carry the id as a string")
            XCTAssertEqual(NotificationID.parse(from: info), 8123, name)
            XCTAssertEqual(NSEHelpers.parseNotificationId(from: info), 8123, name)
            XCTAssertEqual(EspressoNotificationDelegate.extractNotificationId(from: info), 8123, name)
        }
    }

    func testNumberIdIsRead() {
        XCTAssertEqual(NotificationID.parse(from: ["notificationId": NSNumber(value: 8123)]), 8123)
        XCTAssertEqual(NotificationID.parse(from: ["notification_id": 8123 as Int]), 8123)
        XCTAssertEqual(NotificationID.parse(from: ["notification_id": 8123.0 as Double]), 8123)
        XCTAssertEqual(NotificationID.parse(from: ["notification_id": "8123"]), 8123)
    }

    func testCamelCaseWinsOverSnakeCase() {
        XCTAssertEqual(NotificationID.parse(from: ["notificationId": "5", "notification_id": 9]), 5)
    }

    func testAnUnusableValueFallsThroughToTheOtherKey() {
        XCTAssertEqual(NotificationID.parse(from: ["notificationId": "abc", "notification_id": 9]), 9)
    }

    func testUnusableValuesGiveNoId() {
        let unusable: [Any] = [
            "", "abc", "12x", "-5", "+5", " 8123", "8123 ", "1.5", "99999999999999999999",
            NSNumber(value: -1), NSNumber(value: 1.5), NSNumber(value: true), true,
            NSNull(), ["8123"], [String: Any]()
        ]
        for value in unusable {
            XCTAssertNil(NotificationID.parse(value), "\(value) must not be an id")
            XCTAssertNil(NotificationID.parse(from: ["notificationId": value]), "\(value) must not be an id")
        }
        XCTAssertNil(NotificationID.parse(from: [:]))
        XCTAssertNil(NotificationID.parse(nil))
    }

    // MARK: - The delegate reports once

    private func respond(_ info: [AnyHashable: Any], action: String, requestId: String? = nil)
        -> [SpyEventSink.TrackCall] {
        let sink = SpyEventSink()
        let delegate = EspressoNotificationDelegate(eventSink: sink)
        var acked = 0
        delegate.handleNotificationResponse(requestId: requestId, actionIdentifier: action, userInfo: info) {
            acked += 1
        }
        XCTAssertEqual(acked, 1, "the OS completion handler must run exactly once")
        return sink.calls
    }

    func testBodyTapActionAndDismissAreReportedOnceForEveryFixture() throws {
        for name in Self.fixtureNames {
            let info = try userInfo(name)
            XCTAssertEqual(respond(info, action: UNNotificationDefaultActionIdentifier).map(\.kind),
                           [.implicitReceived(8123), .open(8123)], "tap: \(name)")
            XCTAssertEqual(respond(info, action: "view").map(\.kind),
                           [.click(8123, "view")], "action: \(name)")
            XCTAssertEqual(respond(info, action: UNNotificationDismissActionIdentifier).map(\.kind),
                           [.dismissed(8123)], "dismiss: \(name)")
        }
    }

    func testANumericIdIsReportedToo() {
        XCTAssertEqual(respond(["notificationId": NSNumber(value: 8123)],
                               action: UNNotificationDefaultActionIdentifier).map(\.kind),
                       [.implicitReceived(8123), .open(8123)])
    }

    func testAResponseWithoutAUsableIdReportsNothingButIsAcknowledged() {
        XCTAssertEqual(respond(["notificationId": "abc"], action: UNNotificationDefaultActionIdentifier).count, 0)
    }

    func testTheSameResponseDeliveredTwiceIsReportedOnce() throws {
        let info = try userInfo("apns_image.json")
        let sink = SpyEventSink()
        let delegate = EspressoNotificationDelegate(eventSink: sink)
        for _ in 0..<2 {
            delegate.handleNotificationResponse(
                requestId: "req-1", actionIdentifier: UNNotificationDefaultActionIdentifier,
                userInfo: info) {}
        }
        XCTAssertEqual(sink.calls.map(\.kind), [.implicitReceived(8123), .open(8123)])
        // Another action of the same notification is a different response.
        delegate.handleNotificationResponse(
            requestId: "req-1", actionIdentifier: "view", userInfo: info) {}
        // Another notification with the same action is a different response.
        delegate.handleNotificationResponse(
            requestId: "req-2", actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: info) {}
        XCTAssertEqual(sink.calls.map(\.kind), [.implicitReceived(8123), .open(8123), .click(8123, "view"), .open(8123)])
    }

    // MARK: - The silent-push tier reads the string id too

    func testTheSilentPushHandlerReadsTheStringId() throws {
        // The handler no longer enqueues anything (SilentPushTests); it still has to read the
        // string id to know the push is ours.
        XCTAssertTrue(SilentPushHandler.handle(userInfo: try userInfo("apns_silent.json")))
        XCTAssertFalse(SilentPushHandler.handle(userInfo: ["notificationId": "abc"]))
    }
}
