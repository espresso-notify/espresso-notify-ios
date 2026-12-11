// feature: tracking.sessions
// trackAppOpened + influenced_open: TDD test suite.
//
// Contract:
//   - Payload: { "notification_id": 0, "event": "app_opened", "push_token": "<token>" }
//   - notification_id MUST be 0 (sentinel — server correlates against recent sends in 30-min window).
//   - SILENT best-effort (never throws, never crashes host app).
//   - Endpoint: POST /v1/notifications/track
//   - Session debounce: exactly ONE app_opened per foreground activation per session.
//     (becomeActive fires on every activation including control-center dismissal, etc.)
//   - Client NEVER sends the correlation window — hardcoded 30 min server-side.
//
// Server side:
//   - an app_opened is correlated with a recent send (influenced open, 30 min, server-owned)
//   - it is suppressed when a direct open precedes it
//   - POST /v1/notifications/track → 204

import XCTest
@testable import EspressoNotify

// MARK: - TrackAppOpenedTests

final class TrackAppOpenedTests: XCTestCase {

    // MARK: - Helpers (shared with EventTrackerTests)

    private func makeStore(token: String? = "test-push-token") async -> EspressoStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrackAppOpenedTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = EspressoStore(transport: BlockingTransportAO(), container: dir, onError: nil)
        if let token { await store.setLastToken(token) }
        return store
    }

    /// Polls `store.queueCount` until it reaches `target` or the deadline passes.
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

    // MARK: - Core payload assertions

    /// trackAppOpened must enqueue event:"app_opened"
    func testTrackAppOpenedEnqueuesAppOpenedEvent() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackAppOpened()

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["event"] as? String, "app_opened",
                       "trackAppOpened must enqueue event:'app_opened'")
    }

    /// The sentinel notification_id MUST be 0 (server uses it to trigger influenced-open correlation).
    /// CLIENT NEVER sends a real notification_id for app_opened — always 0.
    func testTrackAppOpenedSentinelNotificationIdIsZero() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackAppOpened()

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["notification_id"] as? Int, 0,
                       "trackAppOpened must use sentinel notification_id:0")
    }

    /// push_token is required by the backend to correlate against recent sends.
    func testTrackAppOpenedPayloadContainsPushToken() async {
        let store = await makeStore(token: "tok-app-opened")
        let tracker = EventTracker(store: store)

        tracker.trackAppOpened()

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["push_token"] as? String, "tok-app-opened",
                       "trackAppOpened payload must include push_token from store.lastToken")
    }

    /// Must use POST /v1/notifications/track (same endpoint as all other track events).
    func testTrackAppOpenedPostsToTrackEndpoint() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackAppOpened()

        _ = await waitForQueue(count: 1, in: store)
        let queue = await store.queue
        XCTAssertEqual(queue.first?.endpoint, "/v1/notifications/track",
                       "trackAppOpened must enqueue to /v1/notifications/track")
    }

    func testTrackAppOpenedUsesPostMethod() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackAppOpened()

        _ = await waitForQueue(count: 1, in: store)
        let queue = await store.queue
        XCTAssertEqual(queue.first?.method, "POST",
                       "trackAppOpened must enqueue with method POST")
    }

    // MARK: - SILENT (never throws)

    func testTrackAppOpenedIsSilent() {
        // If this compiles without `try`, the method is non-throwing.
        let store = EspressoStore(
            transport: BlockingTransportAO(),
            container: FileManager.default.temporaryDirectory,
            onError: nil
        )
        let tracker = EventTracker(store: store)
        tracker.trackAppOpened() // must not require `try`
    }

    // MARK: - Payload does NOT include correlation window

    /// The client must NOT send a window/timestamp field. The 30-min window is server-side only.
    func testTrackAppOpenedPayloadHasNoWindowField() async {
        let store = await makeStore()
        let tracker = EventTracker(store: store)

        tracker.trackAppOpened()

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertNil(body?["window"],
                     "trackAppOpened must NOT include a 'window' field (hardcoded 30 min server-side)")
        XCTAssertNil(body?["timestamp"],
                     "trackAppOpened must NOT include a 'timestamp' field")
        XCTAssertNil(body?["influenced_open_window"],
                     "trackAppOpened must NOT include an 'influenced_open_window' field")
    }

    // MARK: - no push token yet: the event waits for it

    func testTrackAppOpenedWithoutATokenWaitsForItAndIsNeverQueuedWithAnEmptyOne() async {
        let store = await makeStore(token: nil)
        let tracker = EventTracker(store: store)

        tracker.trackAppOpened()

        try? await Task.sleep(nanoseconds: 100_000_000)
        let queuedBefore = await store.queueCount
        let waiting = await store.awaitingTokenCount
        XCTAssertEqual(queuedBefore, 0)
        XCTAssertEqual(waiting, 1)

        await store.setLastToken("tok-arrived")

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertEqual(body?["push_token"] as? String, "tok-arrived")
        XCTAssertEqual(body?["event"] as? String, "app_opened")
        XCTAssertEqual(body?["notification_id"] as? Int, 0)
    }

    // MARK: - JSON determinism (required for byte-exact dedup)

    func testTrackAppOpenedBodyIsDeterministic() async {
        let store1 = await makeStore(token: "stable-tok")
        let store2 = await makeStore(token: "stable-tok")
        let tracker1 = EventTracker(store: store1)
        let tracker2 = EventTracker(store: store2)

        tracker1.trackAppOpened()
        tracker2.trackAppOpened()

        _ = await waitForQueue(count: 1, in: store1)
        _ = await waitForQueue(count: 1, in: store2)

        let q1 = await store1.queue
        let q2 = await store2.queue

        XCTAssertEqual(q1.first?.body, q2.first?.body,
                       "trackAppOpened must produce byte-identical JSON for identical inputs (sortedKeys)")
    }

    // MARK: - Debounce: exactly 1 app_opened per session foreground

    /// Multiple rapid calls within the same session must produce exactly 1 enqueued event.
    ///
    /// Debounce: one app_opened per foreground SESSION
    /// (becomeActive fires on every activation, including the control center).
    func testTrackAppOpenedDebounceEmitsOncePerSession() async {
        let store = await makeStore(token: "debounce-tok")
        let tracker = EventTracker(store: store)

        // Simulate multiple rapid foreground activations within the same session
        // (e.g. control center dismiss, incoming call dismissed, etc.)
        tracker.trackAppOpened()
        tracker.trackAppOpened()
        tracker.trackAppOpened()

        // Wait longer than needed to confirm the 2nd/3rd calls are truly dropped
        _ = await waitForQueue(count: 2, in: store, timeout: 0.5)

        let count = await store.queueCount
        XCTAssertEqual(count, 1,
                       "trackAppOpened must emit exactly 1 event per session (debounce)")
    }

    /// After resetSession(), a new call to trackAppOpened must pass through the debounce gate.
    ///
    /// This test verifies the `AtomicFlag` (`_sessionFlag`) logic directly:
    ///   1. First `trackAppOpened()` → flag set → call passes through.
    ///   2. Second `trackAppOpened()` (no reset) → flag already set → call is a no-op (debounced).
    ///   3. `resetAppOpenedSession()` → flag cleared.
    ///   4. Third `trackAppOpened()` → flag set again → call passes through.
    ///
    /// We use a `CountingTransport` that records how many times `send()` is called so we can
    /// assert on the number of distinct enqueue operations without relying on queue drain
    /// timing (which is subject to flush + retry backoff races).
    ///
    /// NOTE on store dedup: the store's byte-exact `(endpoint, body)` dedup will prevent the
    /// third event from being enqueued IF the first is still in queue (they have identical bodies).
    /// We therefore use `CountingTransport` returning 204 for all calls so the queue drains
    /// immediately, allowing the third event's body to be accepted.
    func testTrackAppOpenedAfterSessionResetEmitsAgain() async {
        // Transport: always 204 so events are delivered and removed from queue immediately.
        let counting = CountingTransport()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrackAppOpenedTests-reset-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = EspressoStore(transport: counting, container: dir, onError: nil)
        await store.setLastToken("reset-tok")

        let tracker = EventTracker(store: store)

        // ── Session 1 ──
        tracker.trackAppOpened() // should enqueue (flag: off→on)

        // Poll until the transport has been called at least once (flush delivered the event).
        // CountingTransport always returns 204, so the event is removed immediately.
        let deadline1 = Date().addingTimeInterval(3)
        while Date() < deadline1, counting.sendCount == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        // Also wait for queue to empty (belt + suspenders: ensure remove() has run).
        let deadline1b = Date().addingTimeInterval(3)
        while Date() < deadline1b, await store.queueCount > 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(counting.sendCount, 1,
                       "First session app_opened must trigger exactly 1 send (pre-condition)")

        // ── Within session 1: debounce gate ──
        tracker.trackAppOpened() // should be a no-op (flag: on)
        // Give any (unexpected) enqueue Task time to run and potentially call send().
        try? await Task.sleep(nanoseconds: 100_000_000) // 100 ms
        XCTAssertEqual(counting.sendCount, 1,
                       "Second call within same session must be debounced (no new send)")

        // ── Reset → new session ──
        tracker.resetAppOpenedSession() // flag: on→off

        tracker.trackAppOpened() // should enqueue (flag: off→on)

        // Poll until transport has been called a second time (third app_opened delivered).
        let deadline2 = Date().addingTimeInterval(3)
        while Date() < deadline2, counting.sendCount < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(counting.sendCount, 2,
                       "trackAppOpened must enqueue again after resetAppOpenedSession()")
    }

    // MARK: - Payload only contains the 3 required fields

    /// The payload must have exactly the 3 required keys and no extras.
    func testTrackAppOpenedPayloadHasExactlyThreeFields() async {
        let store = await makeStore(token: "minimal-tok")
        let tracker = EventTracker(store: store)

        tracker.trackAppOpened()

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        XCTAssertNotNil(body, "event must be enqueued")
        XCTAssertEqual(body?.keys.count, 3,
                       "app_opened payload must have exactly 3 fields: event, notification_id, push_token")
        XCTAssertNotNil(body?["event"], "missing 'event' key")
        XCTAssertNotNil(body?["notification_id"], "missing 'notification_id' key")
        XCTAssertNotNil(body?["push_token"], "missing 'push_token' key")
    }

    // MARK: - EspressoEventSink protocol conformance

    /// trackAppOpened must be part of EspressoEventSink so the delegate adapter can
    /// call it without depending on the concrete EventTracker type.
    func testEspressoEventSinkIncludesTrackAppOpened() {
        let store = EspressoStore(
            transport: BlockingTransportAO(),
            container: FileManager.default.temporaryDirectory,
            onError: nil
        )
        // If this compiles, EspressoEventSink has the trackAppOpened method.
        let sink: any EspressoEventSink = EventTracker(store: store)
        XCTAssertNoThrow(try sink.trackAppOpened())
    }

    // MARK: - Influenced-open architecture (documentation/correctness)

    /// Verifies that the sentinel (notification_id:0) is used — not a real notification ID.
    /// A real notification_id in the app_opened event would be incorrect: the server correlates
    /// via push_token against recent sends, not via an explicit notification_id.
    func testTrackAppOpenedDoesNotUseRealNotificationId() async {
        let store = await makeStore(token: "corr-tok")
        let tracker = EventTracker(store: store)

        // There is no parameter for notificationId — the sentinel 0 is hardcoded.
        tracker.trackAppOpened()

        _ = await waitForQueue(count: 1, in: store)
        let body = await firstQueueBody(in: store)
        // Must be 0, not any other value
        let nid = body?["notification_id"] as? Int
        XCTAssertEqual(nid, 0,
                       "app_opened must use sentinel 0; server does the correlation via push_token (#722)")
    }
}

// MARK: - BlockingTransportAO (local copy to avoid cross-file private access)
//
// Using a local struct (not reusing the private BlockingTransport from EventTrackerTests)
// because Swift does not expose private symbols across test files.

private final class BlockingTransportAO: EspressoTransporting, @unchecked Sendable {
    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        throw EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: request.path)
    }
    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }
}

// MARK: - CountingTransport
//
// Transport that always returns 204 and records how many times send() was called.
// Used in testTrackAppOpenedAfterSessionResetEmitsAgain to verify the session debounce
// allows the third call (after reset) while blocking the second (within same session).

private final class CountingTransport: EspressoTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var _sendCount = 0
    var sendCount: Int { lock.withLock { _sendCount } }

    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        lock.withLock { _sendCount += 1 }
        return 204
    }
    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }
}

// feature: tracking.app-opened
