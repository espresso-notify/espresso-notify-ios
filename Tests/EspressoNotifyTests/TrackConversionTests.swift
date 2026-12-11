// trackConversion(notificationId:) TDD test suite.
//
// Contract:
//   - event: "converted"
//   - Payload without value: { "event": "converted", "notification_id": <UInt>, "push_token": "<string>" }
//   - A conversion carries no amount: the server ignores one, revenue goes to POST /v1/conversions.
//   - SILENT best-effort (never throws, never crashes host app).
//   - Endpoint: POST /v1/notifications/track
//   - Idempotency: (notification_id, push_token, event) — DB unique constraint
//   - JSON body deterministic (sortedKeys required for byte-exact dedup)
//   - The server counts the conversion (attribution window / require_click) and answers an idempotent 204.
//

import XCTest
@testable import EspressoNotify

// MARK: - BlockingTransportTC (local to avoid cross-file private access)

private final class BlockingTransportTC: EspressoTransporting, @unchecked Sendable {
    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        throw EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: request.path)
    }
    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }
}

// MARK: - TrackConversionTests

final class TrackConversionTests: XCTestCase {

    // MARK: - Helpers

    private func makeStore(
        transport: any EspressoTransporting = BlockingTransportTC(),
        token: String? = "test-push-token"
    ) async -> EspressoStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrackConversionTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = EspressoStore(transport: transport, container: dir, onError: nil)
        if let token { await store.setLastToken(token) }
        return store
    }

    private func waitForQueue(
        count target: Int,
        in store: EspressoStore,
        timeout: TimeInterval = 3.0
    ) async -> Int {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let count = await store.queueCount
            if count >= target { return count }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000) // 10 ms
        }
        return await store.queueCount
    }

    private func firstQueueBody(in store: EspressoStore) async -> [String: Any]? {
        let queue = await store.queue
        guard let event = queue.first,
              let obj = try? JSONSerialization.jsonObject(with: event.body) as? [String: Any]
        else { return nil }
        return obj
    }

    // MARK: - Core: event type

    func testTrackConversionEnqueuesConvertedEvent() async {
        // TDD: FAILING until trackConversion is added to EventTracker/EspressoEventSink.
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackConversion(notificationId: 42)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["event"] as? String, "converted",
                       "trackConversion must enqueue event:'converted'")
    }

    // MARK: - Core: notification_id

    func testTrackConversionPayloadContainsNotificationId() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackConversion(notificationId: 99)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["notification_id"] as? Int, 99,
                       "trackConversion payload must include notification_id")
    }

    // MARK: - Core: push_token

    func testTrackConversionPayloadContainsPushToken() async {
        let store = await makeStore(token: "tok-conv")
        let tracker = EventTracker(store: store)

        tracker.trackConversion(notificationId: 1)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["push_token"] as? String, "tok-conv",
                       "trackConversion payload must include push_token from store.lastToken")
    }

    // MARK: - Core: endpoint + method

    func testTrackConversionPostsToTrackEndpoint() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackConversion(notificationId: 5)

        _ = await waitForQueue(count: 1, in: store)
        let queue = await store.queue
        XCTAssertEqual(queue.first?.endpoint, "/v1/notifications/track",
                       "trackConversion must enqueue to /v1/notifications/track")
    }

    func testTrackConversionUsesPostMethod() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackConversion(notificationId: 5)

        _ = await waitForQueue(count: 1, in: store)
        let queue = await store.queue
        XCTAssertEqual(queue.first?.method, "POST",
                       "trackConversion must enqueue with method POST")
    }

    // MARK: - SILENT (never throws)

    func testTrackConversionIsSilent() {
        // If this compiles without `try`, the method is non-throwing.
        let store = EspressoStore(
            transport: BlockingTransportTC(),
            container: FileManager.default.temporaryDirectory,
            onError: nil
        )
        let tracker = EventTracker(store: store)
        tracker.trackConversion(notificationId: 100) // must not require `try`
    }

    // MARK: - Optional value: absent when nil

    func testTrackConversionWithoutValueOmitsValueKey() async {
        // value is optional — when nil, the "value" key MUST NOT be present in the payload.
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackConversion(notificationId: 10)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertNil(body?["value"],
                     "trackConversion without value must NOT include 'value' key in payload")
    }

    // MARK: - No amount

    func testTrackConversionHasNoValueParameterAndNeverSendsOne() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackConversion(notificationId: 10)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(Set(body?.keys.map { $0 } ?? []), ["event", "notification_id", "push_token"])
    }

    // MARK: - no push token yet: the event waits for it

    func testTrackConversionWithoutATokenWaitsForItAndIsNeverQueuedWithAnEmptyOne() async {
        let store = await makeStore(token: nil)
        let tracker = EventTracker(store: store)

        tracker.trackConversion(notificationId: 1)

        try? await Task.sleep(nanoseconds: 100_000_000)
        let queuedBefore = await store.queueCount
        let waiting = await store.awaitingTokenCount
        XCTAssertEqual(queuedBefore, 0)
        XCTAssertEqual(waiting, 1)

        await store.setLastToken("tok-arrived")

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["push_token"] as? String, "tok-arrived")
        XCTAssertEqual(body?["event"] as? String, "converted")
        XCTAssertEqual(body?["notification_id"] as? Int, 1)
    }

    // MARK: - Idempotency (byte-exact dedup)

    func testTrackConversionDuplicateIsDeduped() async {
        // Idempotency key: (notification_id, push_token, event). Same as server-side constraint.
        // No-value duplicate (same body bytes) must be deduped.
        let store = await makeStore(token: "same-token")
        let tracker = EventTracker(store: store)

        tracker.trackConversion(notificationId: 7)
        tracker.trackConversion(notificationId: 7)

        _ = await waitForQueue(count: 2, in: store, timeout: 0.5)

        let count = await store.queueCount
        XCTAssertEqual(count, 1,
                       "byte-exact duplicate converted event must be deduped by store.enqueue")
    }

    func testTrackConversionOfDifferentNotificationsAreNotDeduped() async {
        // Different notification id → different body bytes → NOT deduped.
        let store = await makeStore(token: "diff-id-tok")
        let tracker = EventTracker(store: store)

        tracker.trackConversion(notificationId: 7)
        tracker.trackConversion(notificationId: 8)

        _ = await waitForQueue(count: 2, in: store, timeout: 1.0)

        let count = await store.queueCount
        XCTAssertEqual(count, 2,
                       "converted events of different notifications must NOT be deduped (different body bytes)")
    }

    // MARK: - Payload field count without value

    func testTrackConversionWithoutValuePayloadHasExactlyThreeFields() async {
        // Without value: { event, notification_id, push_token } — 3 fields.
        let store = await makeStore(token: "exact-tok")
        let tracker = EventTracker(store: store)

        tracker.trackConversion(notificationId: 55)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertNotNil(body, "event must be enqueued")
        XCTAssertEqual(body?.keys.count, 3,
                       "trackConversion without value must have exactly 3 fields: event, notification_id, push_token")
    }

    // MARK: - JSON determinism (required for byte-exact dedup)

    func testTrackConversionBodyIsDeterministic() async {
        let store1 = await makeStore(token: "stable-tok")
        let store2 = await makeStore(token: "stable-tok")
        let tracker1 = EventTracker(store: store1)
        let tracker2 = EventTracker(store: store2)

        tracker1.trackConversion(notificationId: 99)
        tracker2.trackConversion(notificationId: 99)

        _ = await waitForQueue(count: 1, in: store1)
        _ = await waitForQueue(count: 1, in: store2)

        let q1 = await store1.queue
        let q2 = await store2.queue

        XCTAssertEqual(q1.first?.body, q2.first?.body,
                       "trackConversion must produce byte-identical JSON for identical inputs (sortedKeys)")
    }

    // MARK: - EspressoEventSink protocol conformance

    func testEventSinkConformanceIncludesTrackConversion() {
        // If this compiles, EspressoEventSink has the trackConversion method.
        let store = EspressoStore(
            transport: BlockingTransportTC(),
            container: FileManager.default.temporaryDirectory,
            onError: nil
        )
        let sink: any EspressoEventSink = EventTracker(store: store)
        XCTAssertNoThrow(try sink.trackConversion(notificationId: 0))
    }

    // MARK: - Facade: EspressoNotify.trackConversion (public API)

    func testEspressofacadeTrackConversionIsSilent() {
        // The public EspressoNotify.trackConversion(_:) takes the notification id as a string and
        // has no amount (removed the old notificationId:value: overload). It must be non-throwing
        // and a silent no-op without a runtime. The routing is verified by CustomEventsTests.
        EspressoNotify.trackConversion("1")
        EspressoNotify.trackConversion("not an id")
    }
}

// feature: tracking.conversion
