// feature: tracking.on-opened-callback
// A response is a tap on a message of
// Espresso Notify only when its data carries `notificationId`, the id the server writes: a string of 1 to 15 digits with no
// leading zero, or a whole number from 1 to 2^53 - 1. A local notification of the app, a push of another sender, the old key
// `notification_id` and a malformed id are acknowledged and nothing else happens: no event, no host router, no handler of
// onNotificationOpened, no allow-listed link. The React Native SDK has the same rule.

import XCTest
import UserNotifications
@testable import EspressoNotify

private final class OriginOpener: DeepLinkOpening, @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    var opened: [URL] { lock.withLock { urls } }
    func open(_ url: URL) { lock.withLock { urls.append(url) } }
}

private final class OriginBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [EspressoNotifyOpenedEvent] = []
    var all: [EspressoNotifyOpenedEvent] { lock.withLock { items } }
    func add(_ event: EspressoNotifyOpenedEvent) { lock.withLock { items.append(event) } }
}

final class NotificationTapOriginTests: XCTestCase {

    private struct Rig {
        let delegate: EspressoNotificationDelegate
        let dispatcher: NotificationOpenDispatcher
        let opener: OriginOpener
        let sink: SpyEventSink
        let router: SpyDeepLinkRouter
        let handler: OriginBox
        let subscription: EspressoNotifySubscription
    }

    private func rig() -> Rig {
        let opener = OriginOpener()
        let dispatcher = NotificationOpenDispatcher(handleDeepLinks: true, allowList: ["myapp://"], opener: opener)
        let sink = SpyEventSink()
        let router = SpyDeepLinkRouter()
        let delegate = EspressoNotificationDelegate(eventSink: sink, deepLinkRouter: router, opening: dispatcher)
        let handler = OriginBox()
        let subscription = dispatcher.add { handler.add($0) }
        return Rig(delegate: delegate, dispatcher: dispatcher, opener: opener, sink: sink, router: router, handler: handler, subscription: subscription)
    }

    /// Delivers one response and returns how many times the system's completion handler ran.
    @discardableResult
    private func respond(_ rig: Rig, _ userInfo: [AnyHashable: Any], action: String = UNNotificationDefaultActionIdentifier,
                         requestId: String? = nil) -> Int {
        var completions = 0
        rig.delegate.handleNotificationResponse(requestId: requestId, actionIdentifier: action, userInfo: userInfo,
                                                userText: nil) { completions += 1 }
        return completions
    }

    private func assertNothingHappened(_ rig: Rig, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(rig.sink.calls.count, 0, "\(label): no event", file: file, line: line)
        XCTAssertEqual(rig.router.routedInfos.count, 0, "\(label): no host router call", file: file, line: line)
        XCTAssertEqual(rig.handler.all.count, 0, "\(label): no handler", file: file, line: line)
        XCTAssertEqual(rig.opener.opened.count, 0, "\(label): no link", file: file, line: line)
    }

    // MARK: - what is not a tap on an Espresso Notify message

    func testAResponseThatIsNotAnEspressoTapFiresNothingAndIsAcknowledged() {
        let url: [AnyHashable: Any] = ["url": "myapp://orders/1", "screen": "orders"]
        let foreign: [(String, [AnyHashable: Any])] = [
            ("a local notification with no id", url),
            ("no data at all", [:]),
            ("the id 0 as a number", ["notificationId": NSNumber(value: 0)]),
            ("the id 0 as text", ["notificationId": "0"]),
            ("a negative number", ["notificationId": NSNumber(value: -5)]),
            ("a negative text", ["notificationId": "-5"]),
            ("letters", ["notificationId": "abc"]),
            ("an exponent", ["notificationId": "1e3"]),
            ("a suffix", ["notificationId": "42; drop"]),
            ("a leading zero", ["notificationId": "042"]),
            ("a space", ["notificationId": " 42"]),
            ("a plus sign", ["notificationId": "+5"]),
            ("16 digits", ["notificationId": "1234567890123456"]),
            ("a decimal", ["notificationId": NSNumber(value: 1.5)]),
            ("a whole number as a double", ["notificationId": NSNumber(value: 42.0)]),
            ("a number above 2^53 - 1", ["notificationId": NSNumber(value: Int64(9_007_199_254_740_992))]),
            ("a boolean", ["notificationId": NSNumber(value: true)]),
            ("an empty text", ["notificationId": ""]),
            ("a list", ["notificationId": [5]]),
            ("the key notification_id as a number", ["notification_id": NSNumber(value: 7)]),
            ("the key notification_id as text", ["notification_id": "7"]),
        ]
        for (label, extra) in foreign {
            for action in [UNNotificationDefaultActionIdentifier, "reply", UNNotificationDismissActionIdentifier] {
                let rig = rig()
                var userInfo = url
                for (key, value) in extra { userInfo[key] = value }
                let completions = respond(rig, userInfo, action: action, requestId: "req-\(label)")
                XCTAssertEqual(completions, 1, "\(label) / \(action): the system is always answered, once")
                assertNothingHappened(rig, "\(label) / \(action)")
            }
        }
    }

    func testAForeignResponseDoesNotUseUpTheDeduplicationOfARealOne() {
        let rig = rig()
        respond(rig, ["screen": "orders"], requestId: "same")
        respond(rig, ["notificationId": "42"], requestId: "same")

        XCTAssertEqual(rig.sink.calls.map(\.kind), [.implicitReceived(42), .open(42)])
        XCTAssertEqual(rig.handler.all.count, 1)
    }

    // MARK: - what is a tap on an Espresso Notify message

    func testATapOnAPushThatCarriesTheIdFiresEverything() {
        let rig = rig()
        let completions = respond(rig, ["notificationId": "42", "url": "myapp://orders/1"])

        XCTAssertEqual(completions, 1)
        XCTAssertEqual(rig.sink.calls.map(\.kind), [.implicitReceived(42), .open(42)])
        XCTAssertEqual(rig.router.routedInfos.count, 1)
        XCTAssertEqual(rig.handler.all.map(\.notificationId), [42])
        XCTAssertEqual(rig.opener.opened.map(\.absoluteString), ["myapp://orders/1"])
    }

    func testTheIdAsANumberAndTheLongestIdAreTaps() {
        let rig = rig()
        respond(rig, ["notificationId": NSNumber(value: 7)], requestId: "a")
        respond(rig, ["notificationId": "999999999999999"], requestId: "b")
        respond(rig, ["notificationId": NSNumber(value: Int64(9_007_199_254_740_991))], requestId: "c")

        XCTAssertEqual(rig.sink.calls.map(\.kind), [
            .implicitReceived(7), .open(7),
            .implicitReceived(999_999_999_999_999), .open(999_999_999_999_999),
            .implicitReceived(9_007_199_254_740_991), .open(9_007_199_254_740_991),
        ])
        XCTAssertEqual(rig.handler.all.count, 3)
    }

    func testAButtonAndADismissalOfAPushThatCarriesTheIdAreReportedAsBefore() {
        let rig = rig()
        respond(rig, ["notificationId": "42", "url": "myapp://orders/1"], action: "reply", requestId: "a")
        respond(rig, ["notificationId": "42"], action: UNNotificationDismissActionIdentifier, requestId: "b")

        XCTAssertEqual(rig.sink.calls.map(\.kind), [.click(42, "reply"), .dismissed(42)])
        XCTAssertEqual(rig.handler.all.map(\.actionId), ["reply"], "a dismissal reaches no handler")
        XCTAssertEqual(rig.opener.opened.count, 0, "a button never opens the link")
    }

    // MARK: - the reader of the id

    func testEspressoTapReadsOnlyTheFormTheServerWrites() {
        XCTAssertEqual(NotificationID.espressoTap(from: ["notificationId": "1"]), 1)
        XCTAssertEqual(NotificationID.espressoTap(from: ["notificationId": "123456789012345"]), 123_456_789_012_345)
        XCTAssertEqual(NotificationID.espressoTap(from: ["notificationId": NSNumber(value: 42)]), 42)
        XCTAssertNil(NotificationID.espressoTap(from: ["notificationId": "1234567890123456"]))
        XCTAssertNil(NotificationID.espressoTap(from: ["notificationId": "0"]))
        XCTAssertNil(NotificationID.espressoTap(from: ["notificationId": "01"]))
        XCTAssertNil(NotificationID.espressoTap(from: ["notificationId": "+5"]))
        XCTAssertNil(NotificationID.espressoTap(from: ["notificationId": NSNumber(value: 0)]))
        XCTAssertNil(NotificationID.espressoTap(from: ["notificationId": NSNumber(value: -1)]))
        XCTAssertNil(NotificationID.espressoTap(from: ["notificationId": NSNumber(value: Int64(9_007_199_254_740_992))]))
        XCTAssertNil(NotificationID.espressoTap(from: ["notificationId": NSNumber(value: true)]))
        XCTAssertNil(NotificationID.espressoTap(from: ["notification_id": "7"]))
        XCTAssertNil(NotificationID.espressoTap(from: [:]))
    }
}
