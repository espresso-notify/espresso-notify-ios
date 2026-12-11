// EspressoStore XCTest suite (TDD: written before implementation).
//
// Coverage:
//   - enqueue: event is added to queue; persists to file; never throws (silent path)
//   - drain/flush: 2xx → removes event from queue; persists updated queue
//   - flush: 4xx terminal (400,401,403,404) → removes event + calls onError; does NOT retry
//   - flush: 5xx/network error → bumps attempt (verified via flushOnce), keeps event in queue
//   - flush: 429 → treated as retriable (not dropped)
//   - dedup: duplicate (endpoint, body) is NOT added if already in queue (idempotency)
//   - cap: overflow at N=500 → drops oldest, calls onError once
//   - persist: queue survives across store re-init (file-based persistence)
//   - state: lastToken, externalId, consentGranted accessors (mutable state on actor)
//   - mutations do NOT go through enqueue; they throw directly

import XCTest
@testable import EspressoNotify

// MARK: - Stub transport for store tests

/// Records every call made to `send(_:op:)`, allowing assertions on:
///   - Which requests were sent (endpoints, body)
///   - Whether errors were thrown
///   - How many times an endpoint was called (retry detection)
///
/// Uses `nonisolated(unsafe)` to satisfy EspressoTransporting's Sendable requirement.
/// Test-internal state is protected by a serial DispatchQueue to avoid data races in async send.
final class StubTransport: EspressoTransporting {
    struct Call: Sendable {
        let request: EspressoRequest
        let op: String
    }

    nonisolated(unsafe) private var _calls: [Call] = []
    nonisolated(unsafe) private var _responses: [Result<Int, Error>] = [.success(204)]
    nonisolated(unsafe) private var _responseIndex = 0

    // Serial queue for state mutations (lock-free async-safe alternative).
    private let q = DispatchQueue(label: "StubTransport.serial")

    var calls: [Call] {
        q.sync { _calls }
    }

    func setResponses(_ responses: [Result<Int, Error>]) {
        q.sync {
            _responses = responses
            _responseIndex = 0
        }
    }

    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        let result: Result<Int, Error> = q.sync {
            _calls.append(Call(request: request, op: op))
            let r: Result<Int, Error>
            if _responseIndex < _responses.count - 1 {
                r = _responses[_responseIndex]
                _responseIndex += 1
            } else {
                r = _responses[_responses.count - 1]
            }
            return r
        }
        switch result {
        case .success(let code): return code
        case .failure(let err): throw err
        }
    }

    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }

    func callCount(for endpoint: String) -> Int {
        q.sync { _calls.filter { $0.request.path == endpoint }.count }
    }
}

// MARK: - JSON helper

private func jsonData(_ object: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: object)
}

// MARK: - EspressoStoreTests

final class EspressoStoreTests: XCTestCase {

    private var tempDir: URL!
    private var transport: StubTransport!

    override func setUp() async throws {
        try await super.setUp()
        // Each test gets its own temp directory so tests are fully isolated.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espresso_tests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        transport = StubTransport()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Helper: make a store with the shared stubbed transport

    private func makeStore(onError: (@Sendable (Error) -> Void)? = nil) -> EspressoStore {
        EspressoStore(transport: transport, container: tempDir, onError: onError)
    }

    // MARK: - enqueue: event is added; silent (never throws)

    /// enqueue must never throw, even when the transport would fail.
    func testEnqueueIsSilent() async {
        transport.setResponses([.failure(URLError(.notConnectedToInternet))])
        let store = makeStore()
        // No try — enqueue must be silent
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "opened", "push_token": "tok"]))
        let count = await store.queueCount
        XCTAssertEqual(count, 1, "Event should be in queue after enqueue")
    }

    /// After enqueue, the file on disk reflects the event (atomic write).
    /// We use a network-error stub so the background flush doesn't drain the queue
    /// before we can read the file.
    func testEnqueuePersistsToFile() async throws {
        // Make the transport fail so flush doesn't remove the event.
        transport.setResponses([.failure(EspressoNotifyError.transport(URLError(.notConnectedToInternet)))])
        let store = makeStore()
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "received", "push_token": "tok"]))
        // enqueue() writes the file atomically before spawning the flush Task.
        // Read the queue count (actor-isolated) to ensure we're past the persist() call.
        _ = await store.queueCount
        let fileURL = tempDir.appendingPathComponent("espresso_queue.json")
        let data = try Data(contentsOf: fileURL)
        let events = try JSONDecoder().decode([QueuedEvent].self, from: data)
        // There may be 1 event (if flush hasn't bumped attempt yet) or 1 event with attempt=1.
        // Either way, the event must still be present on disk.
        XCTAssertFalse(events.isEmpty, "At least one event must be persisted to disk after enqueue")
        XCTAssertEqual(events[0].endpoint, "/v1/notifications/track")
    }

    // MARK: - flush: 2xx → event removed from queue

    func testFlushOn2xxRemovesEvent() async throws {
        transport.setResponses([.success(204)])
        let store = makeStore()
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "opened", "push_token": "tok"]))
        await store.flush()
        let count = await store.queueCount
        XCTAssertEqual(count, 0, "Queue should be empty after successful flush")
    }

    /// Successful flush persists the cleared queue to disk.
    func testFlushOn2xxPersistsClearedQueue() async throws {
        transport.setResponses([.success(204)])
        let store = makeStore()
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "opened", "push_token": "tok"]))
        await store.flush()
        let fileURL = tempDir.appendingPathComponent("espresso_queue.json")
        let data = try Data(contentsOf: fileURL)
        let events = try JSONDecoder().decode([QueuedEvent].self, from: data)
        XCTAssertEqual(events.count, 0, "Persisted queue should be empty after flush")
    }

    // MARK: - flush: 4xx terminal → removed from queue + onError called

    func testFlushOn400RemovesAndCallsOnError() async throws {
        transport.setResponses([.failure(EspressoNotifyError.http(status: 400, code: nil, retryAfter: nil, path: "/v1/notifications/track"))])
        // Use atomic flag via a class to work around Sendable closure constraint.
        let errorBox = ErrorBox()
        let store = EspressoStore(transport: transport, container: tempDir) { err in
            errorBox.set(err)
        }
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "opened", "push_token": "tok"]))
        await store.flush()
        let count = await store.queueCount
        XCTAssertEqual(count, 0, "Terminal 4xx should remove event from queue")
        XCTAssertNotNil(errorBox.value, "onError must be called for terminal 4xx")
    }

    func testFlushOn401RemovesEvent() async throws {
        transport.setResponses([.failure(EspressoNotifyError.http(status: 401, code: nil, retryAfter: nil, path: "/v1/notifications/track"))])
        let store = makeStore()
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "opened", "push_token": "tok"]))
        await store.flush()
        let count = await store.queueCount
        XCTAssertEqual(count, 0, "Terminal 401 should drop event")
    }

    func testFlushOn403RemovesEvent() async throws {
        transport.setResponses([.failure(EspressoNotifyError.http(status: 403, code: nil, retryAfter: nil, path: "/v1/notifications/track"))])
        let store = makeStore()
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "opened", "push_token": "tok"]))
        await store.flush()
        let count = await store.queueCount
        XCTAssertEqual(count, 0, "Terminal 403 should drop event")
    }

    func testFlushOn404RemovesEvent() async throws {
        transport.setResponses([.failure(EspressoNotifyError.http(status: 404, code: nil, retryAfter: nil, path: "/v1/notifications/track"))])
        let store = makeStore()
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "opened", "push_token": "tok"]))
        await store.flush()
        let count = await store.queueCount
        XCTAssertEqual(count, 0, "Terminal 404 should drop event")
    }

    // MARK: - flush: 5xx → bumps attempt (keeps event in queue)

    func testFlushOn500BumpsAttemptAndKeepsEvent() async throws {
        // Return a permanent 500 to prevent the event from being dropped.
        transport.setResponses([.failure(EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: "/v1/notifications/track"))])
        let store = makeStore()
        // Reset attempt count by creating event directly via flushOnce (no auto-flush side effects).
        // Use a fresh store here and call flushOnce explicitly.
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "opened", "push_token": "tok"]))
        // Wait for the background flush (from enqueue) to complete.
        // The background Task bumps attempt once.  Then call flushOnce which bumps once more.
        // We'll assert that attempt is > 0 (meaning it was bumped) and the event remains.
        await store.flushOnce()
        let count = await store.queueCount
        XCTAssertEqual(count, 1, "Event must remain in queue after 5xx")
        let attempt = await store.firstEventAttempt
        XCTAssertGreaterThan(attempt, 0, "Attempt count should be > 0 after at least one 5xx")
    }

    // MARK: - flush: 429 → retriable (not dropped)

    func testFlushOn429KeepsEvent() async throws {
        transport.setResponses([.failure(EspressoNotifyError.http(status: 429, code: nil, retryAfter: nil, path: "/v1/notifications/track"))])
        let store = makeStore()
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "opened", "push_token": "tok"]))
        await store.flushOnce()
        let count = await store.queueCount
        XCTAssertEqual(count, 1, "429 should NOT drop the event — retry with backoff")
    }

    // MARK: - dedup: same (endpoint, body) → not added twice

    func testDedupPreventsDuplicateEvents() async {
        let store = makeStore()
        let body = jsonData(["notification_id": 42, "event": "opened", "push_token": "tok"])
        let endpoint = "/v1/notifications/track"
        await store.enqueue(endpoint: endpoint, body: body)
        await store.enqueue(endpoint: endpoint, body: body)   // duplicate
        let count = await store.queueCount
        XCTAssertEqual(count, 1,
                       "Duplicate (endpoint, body) should not be enqueued twice")
    }

    /// Different bodies for the same endpoint are NOT duplicates.
    /// Uses a failing transport so background flush tasks do not drain events before
    /// the assertion runs (making the count reliable).
    func testDedupAllowsDifferentBodies() async {
        transport.setResponses([.failure(EspressoNotifyError.transport(URLError(.notConnectedToInternet)))])
        let store = makeStore()
        let endpoint = "/v1/notifications/track"
        await store.enqueue(endpoint: endpoint, body: jsonData(["event": "opened",  "push_token": "tok"]))
        await store.enqueue(endpoint: endpoint, body: jsonData(["event": "received", "push_token": "tok"]))
        // queueCount is actor-isolated; awaiting it serialises after the enqueue() returns,
        // ensuring we read the count BEFORE any background flush backoff sleep expires.
        let count = await store.queueCount
        XCTAssertEqual(count, 2,
                       "Different bodies at the same endpoint are distinct events")
    }

    // MARK: - cap: overflow drops oldest + calls onError

    /// Tests the queue cap of 500: the (501st) event causes the oldest to be dropped.
    /// We use a transport that returns a network error so the background flush Tasks
    /// don't drain the queue during the fill loop.
    func testQueueCapDropsOldest() async {
        transport.setResponses([.failure(EspressoNotifyError.transport(URLError(.notConnectedToInternet)))])
        let errorBox = ErrorBox()
        let store = EspressoStore(transport: transport, container: tempDir) { err in
            errorBox.set(err)
        }
        // Fill to cap (500) with unique events.
        let cap = 500
        for i in 0..<cap {
            await store.enqueue(endpoint: "/v1/notifications/track",
                                body: jsonData(["i": i, "push_token": "tok"]))
        }
        // Drain all the background flush Tasks by actor-hopping before asserting.
        // Since every enqueue spawns a Task { await flush() }, and flush() bumps attempt
        // (no removal on network error), we just need to wait for them to settle.
        // Adding a brief Task.yield to let the cooperative thread pool flush pending tasks.
        await Task.yield()
        await Task.yield()
        let beforeOverflow = await store.queueCount
        XCTAssertEqual(beforeOverflow, cap, "Queue must hold exactly cap items before overflow")
        // One more → should drop oldest and call onError
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["i": cap, "push_token": "tok"]))
        await Task.yield()
        let afterOverflow = await store.queueCount
        XCTAssertEqual(afterOverflow, cap,
                       "Queue must not exceed cap after overflow")
        XCTAssertNotNil(errorBox.value, "onError should be called on overflow")
    }

    /// The event that goes is the OLDEST one, by identity, and onError hears of it once.
    func testQueueCapDropsTheOldestByIdentity() async throws {
        transport.setResponses([.failure(EspressoNotifyError.transport(URLError(.notConnectedToInternet)))])
        let errorBox = ErrorBox()
        let store = EspressoStore(transport: transport, container: tempDir) { err in errorBox.set(err) }
        let defaultCap = await store.maxQueue
        XCTAssertEqual(defaultCap, 500, "the default cap is the spec's 500")
        for i in 0...500 {            // 501 events
            await store.enqueue(endpoint: "/v1/notifications/track",
                                body: jsonData(["i": i, "push_token": "tok"]), triggerFlush: false)
        }
        let queued = await store.queue.map { event in
            (try? JSONSerialization.jsonObject(with: event.body) as? [String: Any])?["i"] as? Int ?? -1
        }
        XCTAssertEqual(queued.count, 500)
        XCTAssertEqual(queued.first, 1, "event 0, the oldest, was dropped")
        XCTAssertEqual(queued.last, 500, "the newest is kept")
        XCTAssertFalse(queued.contains(0))
        let dropped = await store.droppedCount
        XCTAssertEqual(dropped, 1)
        XCTAssertTrue(errorBox.value is QueueDropped)
    }

    // MARK: - persist: queue survives re-init

    /// The queue file survives across store re-init (simulates process death / re-launch).
    /// We use a network-error stub so the background flush Task doesn't drain the queue
    /// before store2 is initialised.
    func testQueueSurvivesReInit() async throws {
        // Block flush from removing the event.
        transport.setResponses([.failure(EspressoNotifyError.transport(URLError(.notConnectedToInternet)))])
        let store1 = makeStore()
        await store1.enqueue(endpoint: "/v1/notifications/track",
                             body: jsonData(["event": "opened", "push_token": "tok"]))
        // Ensure the persist() call within enqueue has completed before we read back.
        // Reading queueCount is an actor-hop that serialises after the enqueue body returns.
        _ = await store1.queueCount
        // Create a fresh store from the same container directory (simulates re-launch).
        let store2 = makeStore()
        let count = await store2.queueCount
        XCTAssertEqual(count, 1,
                       "Queued events must survive process death (re-init from same container)")
    }

    // MARK: - state: lastToken accessor

    func testSetAndGetLastToken() async {
        let store = makeStore()
        await store.setLastToken("apns_token_abc")
        let token = await store.lastToken
        XCTAssertEqual(token, "apns_token_abc")
    }

    func testSetLastTokenTwiceUpdates() async {
        let store = makeStore()
        await store.setLastToken("token_v1")
        await store.setLastToken("token_v2")
        let token = await store.lastToken
        XCTAssertEqual(token, "token_v2")
    }

    // MARK: - state: externalId accessor

    func testSetAndGetExternalId() async {
        let store = makeStore()
        await store.setExternalId("usr_42")
        let id = await store.externalId
        XCTAssertEqual(id, "usr_42")
    }

    func testClearExternalId() async {
        let store = makeStore()
        await store.setExternalId("usr_42")
        await store.setExternalId(nil as String?)
        let id = await store.externalId
        XCTAssertNil(id)
    }

    // MARK: - state: consentGranted accessor

    func testConsentGrantedDefaultsFalse() async {
        let store = makeStore()
        let granted = await store.consentGranted
        XCTAssertFalse(granted)
    }

    func testSetConsentGranted() async {
        let store = makeStore()
        await store.setConsentGranted(true)
        let granted = await store.consentGranted
        XCTAssertTrue(granted)
    }

    // MARK: - enqueue: multiple events flushed in order

    /// All events in the queue must be sent on a successful flush.
    /// We use a fresh transport (set to 204) and call flush() explicitly after enqueueing.
    /// The exact call count may vary because background flushes from enqueue() may also fire;
    /// we assert that the queue is empty (all events delivered) rather than counting calls.
    func testMultipleEventsAllFlushed() async {
        transport.setResponses([.success(204)])
        let store = makeStore()
        for i in 0..<3 {
            await store.enqueue(endpoint: "/v1/notifications/track",
                                body: jsonData(["i": i, "push_token": "tok"]))
        }
        // Wait for any in-flight background flushes to settle, then do one final flush.
        await store.flush()
        let count = await store.queueCount
        XCTAssertEqual(count, 0, "All events should be flushed on 2xx")
    }

    // MARK: - network error → retriable (not dropped)

    func testNetworkErrorKeepsEvent() async throws {
        transport.setResponses([.failure(EspressoNotifyError.transport(URLError(.notConnectedToInternet)))])
        let store = makeStore()
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "opened", "push_token": "tok"]))
        await store.flushOnce()
        let count = await store.queueCount
        XCTAssertEqual(count, 1, "Network error should NOT drop event")
    }

    // MARK: - state: deviceId accessor

    func testSetAndGetDeviceId() async {
        let store = makeStore()
        await store.setDeviceId("stable-uuid-1234")
        let id = await store.deviceId
        XCTAssertEqual(id, "stable-uuid-1234", "deviceId should round-trip through setDeviceId")
    }

    func testDeviceIdDefaultsNil() async {
        let store = makeStore()
        let id = await store.deviceId
        XCTAssertNil(id, "deviceId should default to nil before setDeviceId is called")
    }

    func testSetDeviceIdOverwritesPreviousValue() async {
        let store = makeStore()
        await store.setDeviceId("uuid-v1")
        await store.setDeviceId("uuid-v2")
        let id = await store.deviceId
        XCTAssertEqual(id, "uuid-v2", "setDeviceId should overwrite previous value")
    }

    // MARK: - max retry cap: events dropped at load when attempt >= maxAttempt

    /// When a persisted event has attempt >= maxAttempt, it is dropped (and onError called)
    /// when the store is LOADED from disk (init-time zombie GC).
    ///
    /// Test flow:
    ///   1. Enqueue event into store1.
    ///   2. Bump attempt to maxAttempt via repeated flushOnce() calls (each bumps +1 on 5xx).
    ///      We bump until firstEventAttempt >= maxAttempt, accounting for any background
    ///      flush tasks also bumping the event.
    ///   3. Once attempt >= maxAttempt, the event is persisted to disk with a high count.
    ///   4. Create store2 from the same container. Init filters events with attempt >= maxAttempt.
    ///   5. Assert: queue empty + onError called.
    func testMaxAttemptThresholdDropsEventAtLoad() async throws {
        transport.setResponses([.failure(EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: "/v1/notifications/track"))])
        // Use a low maxAttempt (3) so the test only needs a few iterations.
        let maxAttempt = 3
        let store1 = EspressoStore(transport: transport, container: tempDir, maxAttempt: maxAttempt)
        await store1.enqueue(endpoint: "/v1/notifications/track",
                             body: jsonData(["event": "opened", "push_token": "tok"]))
        // Bump attempt to >= maxAttempt via flushOnce.
        // Each call bumps by 1 on non-terminal errors.  Background flush tasks from enqueue()
        // may also bump the count, so we loop until the threshold is reached.
        while await store1.firstEventAttempt < maxAttempt {
            await store1.flushOnce()
        }
        let attemptBeforeReload = await store1.firstEventAttempt
        XCTAssertGreaterThanOrEqual(attemptBeforeReload, maxAttempt,
                                    "Event should have attempt >= maxAttempt before reload")

        // Simulate process re-launch: create a new store from the same container.
        // Init-time zombie GC should filter out events with attempt >= maxAttempt.
        let errorBox = ErrorBox()
        let store2 = EspressoStore(transport: transport, container: tempDir, onError: { err in
            errorBox.set(err)
        }, maxAttempt: maxAttempt)
        let count = await store2.queueCount
        XCTAssertEqual(count, 0, "Zombie event (attempt >= maxAttempt) should be dropped at load")
        XCTAssertNotNil(errorBox.value, "onError must be called for each zombie event dropped at load")
    }

    /// Events with attempt < maxAttempt must survive a store reload.
    func testBelowMaxAttemptSurvivesReload() async throws {
        transport.setResponses([.failure(EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: "/v1/notifications/track"))])
        // Use a high maxAttempt so a single bump does NOT trigger zombie GC.
        let store1 = EspressoStore(transport: transport, container: tempDir, maxAttempt: 100)
        await store1.enqueue(endpoint: "/v1/notifications/track",
                             body: jsonData(["event": "opened", "push_token": "tok"]))
        // Bump once — well below maxAttempt=100.
        await store1.flushOnce() // attempt → 1 (or a bit more if background flush also ran)

        // Reload — event should survive (attempt < maxAttempt=100).
        let store2 = EspressoStore(transport: transport, container: tempDir, maxAttempt: 100)
        let count = await store2.queueCount
        XCTAssertEqual(count, 1, "Event with attempt < maxAttempt must survive store reload")
    }

    // MARK: - foreground flush: NotificationCenter post triggers flush

    /// Posting willEnterForegroundNotification (or the custom cross-platform equivalent)
    /// must trigger a flush.  We verify by confirming a queued event is sent after the
    /// notification is posted (transport returns 204 so event is removed on flush).
    func testForegroundNotificationTriggerFlush() async throws {
        // First request fails (network down), second succeeds (foreground resumed).
        transport.setResponses([
            .failure(EspressoNotifyError.transport(URLError(.notConnectedToInternet))),
            .success(204)
        ])
        let store = EspressoStore(transport: transport, container: tempDir)
        await store.start()
        await store.enqueue(endpoint: "/v1/notifications/track",
                            body: jsonData(["event": "opened", "push_token": "tok"]))
        // Simulate foreground: post the notification EspressoStore subscribes to.
        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)
        // Allow the async flush Task spawned by the notification handler to complete.
        // We poll with yields rather than a fixed sleep — typically resolves in 1-2 hops.
        for _ in 0..<20 {
            await Task.yield()
            let count = await store.queueCount
            if count == 0 { break }
        }
        let count = await store.queueCount
        XCTAssertEqual(count, 0, "Foreground notification must trigger flush and drain the queue")
    }
}

// MARK: - ErrorBox (Sendable helper for onError closure tests)

/// Thread-safe error holder for testing onError callbacks.
/// Avoids mutable capture in @Sendable closures.
final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Error?
    var value: Error? {
        lock.lock(); defer { lock.unlock() }
        return _value
    }
    func set(_ error: Error) {
        lock.lock(); defer { lock.unlock() }
        _value = error
    }
}

// feature: platform.error-hook

// feature: queue.offline
// feature: queue.cap
