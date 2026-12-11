// EventTracker XCTest suite (TDD: written BEFORE implementation).
//
// Coverage:
//   trackOpen:
//     - enqueues POST /v1/notifications/track with event:"opened"
//     - payload contains notification_id, event, push_token
//     - silent: never throws
//     - byte-exact dedup: second call with same args does NOT add a second queue entry
//   trackClick:
//     - enqueues POST /v1/notifications/track with event:"clicked"
//     - payload contains notification_id, event, push_token
//     - action_id is NOT sent (backend has no such field; silently discarded if sent)
//     - silent: never throws
//   trackDismissed:
//     - enqueues POST /v1/notifications/track with event:"dismissed"
//   EspressoEventSink protocol conformance
//   JSON body is deterministic (sortedKeys) so byte-exact dedup works
//   push_token from store.lastToken (nil → empty string, honest fallback)
//   notification_id:0 is valid (app_opened sentinel uses 0)
//
// Test strategy:
//   Transport is configured to BLOCK (return 5xx so flush retries without removing),
//   allowing assertions on the in-queue event bodies. This is the correct pattern for
//   testing enqueue (not flush) behaviour.
//
// Contract:
//   - track* SILENT best-effort, never throw
//   - POST /v1/notifications/track → 204
//   - Idempotency: (notification_id, push_token, event) — DB unique constraint

import XCTest
@testable import EspressoNotify

// MARK: - BlockingTransport
//
// Transport that always returns 500 so flush() never removes events from the queue.
// This lets tests assert on queue contents without racing against flush.
// The bump() call inside flush's error handler is harmless — attempt is incremented
// but the event stays in queue, which is exactly what we need for payload inspection.

private final class BlockingTransport: EspressoTransporting, @unchecked Sendable {
    struct Call: Sendable {
        let request: EspressoRequest
        let op: String
    }

    private let lock = NSLock()
    private var _calls: [Call] = []

    var calls: [Call] {
        lock.withLock { _calls }
    }

    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        lock.withLock { _calls.append(Call(request: request, op: op)) }
        // Return 500 so flush retries (event stays in queue).
        throw EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: request.path)
    }

    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }
}

// MARK: - EventTrackerTests

final class EventTrackerTests: XCTestCase {

    // MARK: - Helpers

    /// Builds a minimal EspressoStore backed by a unique tmp directory.
    /// Uses `BlockingTransport` by default so flush never removes enqueued events.
    private func makeStore(
        transport: any EspressoTransporting = BlockingTransport(),
        token: String? = "test-push-token"
    ) async -> EspressoStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EventTrackerTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = EspressoStore(transport: transport, container: dir, onError: nil)
        if let token { await store.setLastToken(token) }
        return store
    }

    /// Decode the body of the first queued event in `store` as [String: Any].
    private func firstQueueBody(in store: EspressoStore) async -> [String: Any]? {
        let queue = await store.queue
        guard let event = queue.first,
              let obj = try? JSONSerialization.jsonObject(with: event.body) as? [String: Any]
        else { return nil }
        return obj
    }

    /// Polls `store.queueCount` until it reaches `target` or the deadline passes.
    /// Returns the final count.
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
            try? await Task.sleep(nanoseconds: 10_000_000) // 10 ms between polls
        }
        return await store.queueCount
    }

    // MARK: - trackOpen: enqueues correct payload

    func testTrackOpenEnqueuesOpenedEvent() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackOpen(42)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["event"] as? String, "opened",
                       "trackOpen must enqueue event:'opened'")
    }

    func testTrackOpenPayloadContainsNotificationId() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackOpen(123)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["notification_id"] as? Int, 123,
                       "trackOpen payload must include notification_id")
    }

    func testTrackOpenPayloadContainsPushToken() async {
        let store = await makeStore(token: "tok-abc")
        let tracker = EventTracker(store: store)

        tracker.trackOpen(1)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["push_token"] as? String, "tok-abc",
                       "trackOpen payload must include push_token from store.lastToken")
    }

    func testTrackOpenPostsToTrackEndpoint() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackOpen(5)

        _ = await waitForQueue(count: 1, in: store)
        let queue = await store.queue
        XCTAssertEqual(queue.first?.endpoint, "/v1/notifications/track",
                       "trackOpen must enqueue to /v1/notifications/track")
    }

    func testTrackOpenUsesPostMethod() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackOpen(5)

        _ = await waitForQueue(count: 1, in: store)
        let queue = await store.queue
        XCTAssertEqual(queue.first?.method, "POST",
                       "trackOpen must enqueue with method POST")
    }

    // MARK: - trackOpen: SILENT (never throws)

    func testTrackOpenIsSilent() {
        // If this compiles without `try`, the method is non-throwing.
        let store = EspressoStore(
            transport: BlockingTransport(),
            container: FileManager.default.temporaryDirectory,
            onError: nil
        )
        let tracker = EventTracker(store: store)
        tracker.trackOpen(99)
    }

    // MARK: - trackOpen: idempotency (byte-exact dedup)

    func testTrackOpenDuplicateIsDeduped() async {
        let store = await makeStore(token: "same-token")
        let tracker = EventTracker(store: store)

        // Fire twice synchronously with the same arguments.
        tracker.trackOpen(7)
        tracker.trackOpen(7)

        // Wait until both Tasks have had a chance to enqueue (we fired 2 Tasks, so poll
        // for count >= 2 — if dedup works, we'll hit timeout and still see count == 1;
        // if dedup is broken we'll see count == 2 early and the final assert will catch it).
        // Using waitForQueue (polling, not a flat sleep) avoids false-pass on slow CI.
        _ = await waitForQueue(count: 2, in: store, timeout: 0.5)

        let count = await store.queueCount
        XCTAssertEqual(count, 1,
                       "byte-exact duplicate must be deduped by store.enqueue (not added twice)")
    }

    // MARK: - trackClick: enqueues correct payload

    func testTrackClickEnqueuesClickedEvent() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackClick(10, action: "com.example.reply")

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["event"] as? String, "clicked",
                       "trackClick must enqueue event:'clicked'")
    }

    func testTrackClickPayloadContainsNotificationId() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackClick(55, action: "act-id")

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["notification_id"] as? Int, 55,
                       "trackClick payload must include notification_id")
    }

    func testTrackClickPayloadContainsPushToken() async {
        let store = await makeStore(token: "tok-click")
        let tracker = EventTracker(store: store)

        tracker.trackClick(3, action: "like")

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["push_token"] as? String, "tok-click",
                       "trackClick payload must include push_token from store.lastToken")
    }

    func testTrackClickIncludesTheActionId() async {
        // The backend takes `action_id` on `clicked`, so the identifier of the
        // tapped button travels in the body. This replaces the old assertion that it was omitted.
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackClick(8, action: "com.app.like")

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["action_id"] as? String, "com.app.like",
                       "trackClick must send the button id as action_id")
    }

    func testTrackClickPostsToTrackEndpoint() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackClick(2, action: "x")

        _ = await waitForQueue(count: 1, in: store)
        let queue = await store.queue
        XCTAssertEqual(queue.first?.endpoint, "/v1/notifications/track",
                       "trackClick must enqueue to /v1/notifications/track")
    }

    // MARK: - trackClick: SILENT (never throws)

    func testTrackClickIsSilent() {
        let store = EspressoStore(
            transport: BlockingTransport(),
            container: FileManager.default.temporaryDirectory,
            onError: nil
        )
        let tracker = EventTracker(store: store)
        tracker.trackClick(0, action: "noop")
    }

    // MARK: - trackDismissed

    func testTrackDismissedEnqueuesDismissedEvent() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackDismissed(77)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["event"] as? String, "dismissed",
                       "trackDismissed must enqueue event:'dismissed'")
    }

    func testTrackDismissedPayloadContainsNotificationId() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackDismissed(33)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["notification_id"] as? Int, 33,
                       "trackDismissed payload must include notification_id")
    }

    func testTrackDismissedIsSilent() {
        let store = EspressoStore(
            transport: BlockingTransport(),
            container: FileManager.default.temporaryDirectory,
            onError: nil
        )
        let tracker = EventTracker(store: store)
        tracker.trackDismissed(1) // must not throw
    }

    // MARK: - EspressoEventSink protocol conformance

    func testEventTrackerConformsToEspressoEventSink() {
        let store = EspressoStore(
            transport: BlockingTransport(),
            container: FileManager.default.temporaryDirectory,
            onError: nil
        )
        let tracker: any EspressoEventSink = EventTracker(store: store)
        // Use via the protocol to confirm all required methods are satisfied.
        XCTAssertNoThrow(try tracker.trackOpen(0))
        XCTAssertNoThrow(try tracker.trackDismissed(0))
        XCTAssertNoThrow(try tracker.trackClick(0, action: "a"))
        XCTAssertNoThrow(try tracker.trackReceived(0))
    }

    // MARK: - JSON body is deterministic (sortedKeys)

    func testTrackOpenBodyIsDeterministicAcrossCalls() async {
        let store1 = await makeStore(token: "stable-tok")
        let store2 = await makeStore(token: "stable-tok")
        let tracker1 = EventTracker(store: store1)
        let tracker2 = EventTracker(store: store2)

        tracker1.trackOpen(99)
        tracker2.trackOpen(99)

        _ = await waitForQueue(count: 1, in: store1)
        _ = await waitForQueue(count: 1, in: store2)

        let q1 = await store1.queue
        let q2 = await store2.queue

        XCTAssertNotNil(q1.first?.body,
                        "store1 must have an enqueued event (pre-condition)")
        XCTAssertNotNil(q2.first?.body,
                        "store2 must have an enqueued event (pre-condition)")
        XCTAssertEqual(q1.first?.body, q2.first?.body,
                       "EventTracker must produce byte-identical JSON for identical inputs (sortedKeys required for dedup)")
    }

    // MARK: - notification_id:0 is valid

    func testTrackOpenWithZeroNotificationId() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackOpen(0)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["notification_id"] as? Int, 0,
                       "notification_id:0 is a valid value (used by app_opened sentinel)")
    }

    // MARK: - no push token yet: the event waits for it

    func testTrackOpenWithoutATokenWaitsForItAndIsNeverQueuedWithAnEmptyOne() async {
        let store = await makeStore(token: nil)
        let tracker = EventTracker(store: store)

        tracker.trackOpen(1)

        try? await Task.sleep(nanoseconds: 100_000_000)
        let queuedBefore = await store.queueCount
        let waiting = await store.awaitingTokenCount
        XCTAssertEqual(queuedBefore, 0, "nothing is queued, so nothing can be sent, without a token")
        XCTAssertEqual(waiting, 1, "the event waits for the token")

        await store.setLastToken("tok-arrived")                 // the register worked

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["push_token"] as? String, "tok-arrived", "it goes with the token that arrived")
        XCTAssertEqual(body?["event"] as? String, "opened")
        XCTAssertEqual(body?["notification_id"] as? Int, 1)
        let stillWaiting = await store.awaitingTokenCount
        XCTAssertEqual(stillWaiting, 0)
    }

    // MARK: - trackClick does NOT include action_id for trackOpen

    func testTrackOpenDoesNotIncludeActionId() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackOpen(10)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertNil(body?["action_id"],
                     "trackOpen must NOT include action_id in payload (only trackClick does)")
    }

    // MARK: - trackReceived

    func testTrackReceivedEnqueuesReceivedEvent() async {
        // trackReceived must enqueue event:"received"
        // Only fires reliably from the NSE (mutable-content:1 alert push).
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackReceived(42)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["event"] as? String, "received",
                       "trackReceived must enqueue event:'received'")
    }

    func testTrackReceivedPayloadContainsNotificationId() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackReceived(88)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["notification_id"] as? Int, 88,
                       "trackReceived payload must include notification_id")
    }

    func testTrackReceivedPayloadContainsPushToken() async {
        let store = await makeStore(token: "tok-rcv")
        let tracker = EventTracker(store: store)

        tracker.trackReceived(7)

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["push_token"] as? String, "tok-rcv",
                       "trackReceived payload must include push_token from store.lastToken")
    }

    func testTrackReceivedPostsToTrackEndpoint() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackReceived(1)

        _ = await waitForQueue(count: 1, in: store)
        let queue = await store.queue
        XCTAssertEqual(queue.first?.endpoint, "/v1/notifications/track",
                       "trackReceived must enqueue to /v1/notifications/track")
    }

    func testTrackReceivedUsesPostMethod() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackReceived(2)

        _ = await waitForQueue(count: 1, in: store)
        let queue = await store.queue
        XCTAssertEqual(queue.first?.method, "POST",
                       "trackReceived must enqueue with method POST")
    }

    func testTrackReceivedIsSilent() {
        // trackReceived SILENT, never throws.
        let store = EspressoStore(
            transport: BlockingTransport(),
            container: FileManager.default.temporaryDirectory,
            onError: nil
        )
        let tracker = EventTracker(store: store)
        tracker.trackReceived(5) // must not throw
    }

    func testTrackReceivedDuplicateIsDeduped() async {
        // Idempotency key (notification_id, event, push_token) — same as server.
        // Byte-exact dedup in store.enqueue prevents double-enqueue.
        let store = await makeStore(token: "dedup-tok")
        let tracker = EventTracker(store: store)

        tracker.trackReceived(9)
        tracker.trackReceived(9)

        _ = await waitForQueue(count: 2, in: store, timeout: 0.5)

        let count = await store.queueCount
        XCTAssertEqual(count, 1,
                       "duplicate received event must be deduped by store.enqueue (byte-exact)")
    }

    func testTrackReceivedBodyIsDeterministic() async {
        // Deterministic JSON required for byte-exact dedup.
        let store1 = await makeStore(token: "stable-tok")
        let store2 = await makeStore(token: "stable-tok")
        let tracker1 = EventTracker(store: store1)
        let tracker2 = EventTracker(store: store2)

        tracker1.trackReceived(50)
        tracker2.trackReceived(50)

        _ = await waitForQueue(count: 1, in: store1)
        _ = await waitForQueue(count: 1, in: store2)

        let q1 = await store1.queue
        let q2 = await store2.queue

        XCTAssertEqual(q1.first?.body, q2.first?.body,
                       "trackReceived must produce byte-identical JSON for identical inputs (sortedKeys)")
    }
}

// feature: tracking.received
// feature: tracking.dismissed
