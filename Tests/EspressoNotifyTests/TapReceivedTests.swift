// The implicit `received` on a tap.
//
// feature: tracking.received
//
//  - A tap with no prior `received` (no marker, no foreground report) reports `received` (implicit), then `opened`.
//  - A tap after a foreground `received` reports only `opened`.
//  - A tap after an extension marker reports only `opened`.
//  - The implicit event carries `implicit: true` in the body; a plain `received` does not.
//  - A second tap of the same id reports `received` once.
//  - A tap on an action button or a dismissal adds no `received`.

import XCTest
import UserNotifications
@testable import EspressoNotify

/// Fails every send with a 500 so the events stay in the queue for inspection.
private final class HoldingTransport: EspressoTransporting, @unchecked Sendable {
    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        throw EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: request.path)
    }
    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }
}

final class TapReceivedTests: XCTestCase {

    private var group: String!

    override func setUp() {
        super.setUp()
        group = "group.test.tapreceived.\(UUID().uuidString)"
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: group)
        super.tearDown()
    }

    private let visible: [AnyHashable: Any] = [
        "aps": ["alert": ["title": "t", "body": "b"]], "notificationId": "8123",
    ]

    private func tap(_ d: EspressoNotificationDelegate, request: String = "req-1",
                     action: String = UNNotificationDefaultActionIdentifier) {
        d.handleNotificationResponse(requestId: request, actionIdentifier: action, userInfo: visible,
                                     completionHandler: {})
    }

    func testATapWithNothingReportedReportsReceivedThenOpened() {
        let sink = SpyEventSink()
        tap(EspressoNotificationDelegate(eventSink: sink, appGroupId: group))
        XCTAssertEqual(sink.calls.map(\.kind), [.implicitReceived(8123), .open(8123)])
    }

    func testATapWithoutAnAppGroupReportsReceivedThenOpened() {
        let sink = SpyEventSink()
        tap(EspressoNotificationDelegate(eventSink: sink))
        XCTAssertEqual(sink.calls.map(\.kind), [.implicitReceived(8123), .open(8123)])
    }

    func testATapAfterAForegroundReceivedReportsOnlyOpened() {
        let sink = SpyEventSink()
        let d = EspressoNotificationDelegate(eventSink: sink, appGroupId: group)
        d.handleWillPresent(requestId: "req-1", userInfo: visible, title: "t", body: "b") { _, _ in }
        tap(d, request: "req-2")
        XCTAssertEqual(sink.calls.map(\.kind), [.received(8123), .open(8123)])
    }

    func testAForegroundReceivedWithoutAnAppGroupAlsoCounts() {
        let sink = SpyEventSink()
        let d = EspressoNotificationDelegate(eventSink: sink)
        d.handleWillPresent(requestId: "req-1", userInfo: visible, title: "t", body: "b") { _, _ in }
        tap(d, request: "req-2")
        XCTAssertEqual(sink.calls.map(\.kind), [.received(8123), .open(8123)])
    }

    func testATapAfterAnExtensionMarkerReportsOnlyOpened() {
        ReceivedMarkers.record(8123, appGroupId: group)
        let sink = SpyEventSink()
        tap(EspressoNotificationDelegate(eventSink: sink, appGroupId: group))
        XCTAssertEqual(sink.calls.map(\.kind), [.open(8123)])
    }

    func testASecondTapOfTheSameIdReportsReceivedOnce() {
        let sink = SpyEventSink()
        let d = EspressoNotificationDelegate(eventSink: sink, appGroupId: group)
        tap(d, request: "req-1")
        tap(d, request: "req-2")
        XCTAssertEqual(sink.calls.map(\.kind), [.implicitReceived(8123), .open(8123), .open(8123)])
    }

    func testAnActionButtonAndADismissalAddNoReceived() {
        let sink = SpyEventSink()
        let d = EspressoNotificationDelegate(eventSink: sink, appGroupId: group)
        tap(d, request: "req-1", action: "com.example.reply")
        tap(d, request: "req-2", action: UNNotificationDismissActionIdentifier)
        XCTAssertEqual(sink.calls.map(\.kind), [.click(8123, "com.example.reply"), .dismissed(8123)])
    }

    // MARK: - the body

    private func makeStore() async -> EspressoStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TapReceived-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = EspressoStore(transport: HoldingTransport(), container: dir, onError: nil)
        await store.setLastToken("test-push-token")
        return store
    }

    private func bodies(_ store: EspressoStore, count: Int) async -> [[String: Any]] {
        let deadline = Date().addingTimeInterval(3)
        while await store.queueCount < count, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        return await store.queue.compactMap {
            try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any]
        }
    }

    func testTheImplicitReceivedCarriesTheFlagAndComesBeforeOpened() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)
        tracker.trackReceivedImplicit(8123)
        tracker.trackOpen(8123)
        let all = await bodies(store, count: 2)
        XCTAssertEqual(all.map { $0["event"] as? String }, ["received", "opened"])
        XCTAssertEqual(all.first?["implicit"] as? Bool, true)
        XCTAssertNil(all.last?["implicit"])
    }

    func testAPlainReceivedHasNoFlag() async {
        let store = await makeStore()
        EventTracker(store: store).trackReceived(8123)
        let all = await bodies(store, count: 1)
        XCTAssertNil(all.first?["implicit"])
    }
}
