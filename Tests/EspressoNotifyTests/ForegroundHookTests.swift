// The per-message foreground hook.
//
// feature: delivery.foreground-presentation
//
//  - The options the hook returns map to the presentation options of that push.
//  - A hook that returns nil presents nothing, and the push is still reported as received once.
//  - With no hook the config default applies.
//  - A hook that throws leaves the default and logs once.
//  - The hook sees the id, title, body and custom keys (without system keys).
//  - A newer hook replaces the old one; cancelling removes it and restores the default.
//  - The facade registers on the process hook before initialize and the runtime delegate honors it.

import XCTest
import UserNotifications
@testable import EspressoNotify

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [EspressoForegroundNotification] = []
    func add(_ item: EspressoForegroundNotification) { lock.withLock { items.append(item) } }
    var all: [EspressoForegroundNotification] { lock.withLock { items } }
}

private struct Boom: Error {}

final class ForegroundHookTests: XCTestCase {

    private let info: [AnyHashable: Any] = [
        "aps": ["alert": ["title": "t", "body": "b"]], "notificationId": "8123", "url": "myapp://x", "gcm.n": "1", "n": 3,
    ]

    private func present(_ delegate: EspressoNotificationDelegate, title: String? = "Sale", body: String? = "Now") -> UNNotificationPresentationOptions {
        var result: UNNotificationPresentationOptions?
        delegate.handleWillPresent(requestId: UUID().uuidString, userInfo: info, title: title, body: body) { options, _ in result = options }
        return result ?? [.alert]
    }

    func testTheHookOutputMapsToTheOptions() {
        let hook = ForegroundHook()
        let delegate = EspressoNotificationDelegate(eventSink: SpyEventSink(), foregroundHook: hook)
        let cases: [(EspressoForegroundPresentation, UNNotificationPresentationOptions)] = [
            (EspressoForegroundPresentation(), [.banner, .list, .sound, .badge]),
            (EspressoForegroundPresentation(banner: false), [.list, .sound, .badge]),
            (EspressoForegroundPresentation(list: false), [.banner, .sound, .badge]),
            (EspressoForegroundPresentation(sound: false), [.banner, .list, .badge]),
            (EspressoForegroundPresentation(badge: false), [.banner, .list, .sound]),
            (EspressoForegroundPresentation(banner: false, list: false, sound: false, badge: false), []),
        ]
        for (presentation, expected) in cases {
            let sub = hook.set { _ in presentation }
            XCTAssertEqual(present(delegate), expected)
            sub.cancel()
        }
    }

    func testNilPresentsNothingAndReportsNothing() {
        let hook = ForegroundHook()
        let sink = SpyEventSink()
        let delegate = EspressoNotificationDelegate(eventSink: sink, foregroundHook: hook)
        _ = hook.set { _ in nil }
        XCTAssertEqual(present(delegate), [])
        XCTAssertEqual(sink.calls.map(\.kind), [.received(8123)], "the hook never changes what is reported: received once")
    }

    func testNoHookUsesTheDefault() {
        let hook = ForegroundHook()
        XCTAssertEqual(present(EspressoNotificationDelegate(eventSink: SpyEventSink(), foregroundHook: hook)),
                       [.banner, .list, .badge, .sound])
        XCTAssertEqual(present(EspressoNotificationDelegate(eventSink: SpyEventSink(), foregroundOptions: [.banner], foregroundHook: hook)),
                       [.banner])
    }

    func testAThrowingHookFallsBackToTheDefault() {
        let hook = ForegroundHook()
        let delegate = EspressoNotificationDelegate(eventSink: SpyEventSink(), foregroundOptions: [.list], foregroundHook: hook)
        _ = hook.set { _ in throw Boom() }
        XCTAssertEqual(present(delegate), [.list])
        XCTAssertEqual(present(delegate), [.list], "a second throw still answers the default")
    }

    func testTheHookSeesThePush() {
        let hook = ForegroundHook()
        let seen = Seen()
        _ = hook.set { seen.add($0); return EspressoForegroundPresentation() }
        let delegate = EspressoNotificationDelegate(eventSink: SpyEventSink(), foregroundHook: hook)
        _ = present(delegate)
        _ = present(delegate, title: "", body: nil)
        XCTAssertEqual(seen.all.first, EspressoForegroundNotification(
            notificationId: 8123, title: "Sale", body: "Now", data: ["notificationId": "8123", "url": "myapp://x", "n": "3"]))
        XCTAssertNil(seen.all.last?.title, "an empty title is no title")
        XCTAssertNil(seen.all.last?.body)
    }

    func testANewerHookReplacesAndCancelRestoresTheDefault() {
        let hook = ForegroundHook()
        let delegate = EspressoNotificationDelegate(eventSink: SpyEventSink(), foregroundHook: hook)
        let first = hook.set { _ in EspressoForegroundPresentation(banner: false, list: false, sound: false, badge: false) }
        let second = hook.set { _ in EspressoForegroundPresentation(sound: false) }
        XCTAssertEqual(present(delegate), [.banner, .list, .badge])
        first.cancel()
        XCTAssertEqual(present(delegate), [.banner, .list, .badge], "closing an old handle leaves the newer hook")
        second.cancel()
        XCTAssertEqual(present(delegate), [.banner, .list, .badge, .sound])
    }

    func testTheFacadeHookReachesTheRuntimeDelegate() throws {
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil; ForegroundHook.shared.clear() }
        let sub = EspressoNotify.onForegroundNotification { _ in EspressoForegroundPresentation(banner: true, list: false, sound: false, badge: false) }
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend())
        let delegate = try EspressoNotify.notificationDelegate
        XCTAssertEqual(present(delegate), [.banner])
        sub.cancel()
        XCTAssertEqual(present(delegate), [.banner, .list, .badge, .sound])
    }
}
