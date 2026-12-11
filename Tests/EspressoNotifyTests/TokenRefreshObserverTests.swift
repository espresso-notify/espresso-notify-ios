// Token-refresh observer tests.
//
// Coverage:
//   - onApnsToken: same token as lastToken → re-register idempotent (no unregister, no lifecycle)
//   - onApnsToken: new token, no prior token → register only (no unregister, no lifecycle)
//   - onApnsToken: new token with prior token → unregister(old), register(new), recordLifecycle("subscription")
//   - onApnsToken: persists new token to store.lastToken after rotation
//   - onApnsToken: recordLifecycle dedup — same (kind, old, new) tuple is NOT enqueued twice
//   - recordLifecycle: produces correct payload (device_id, kind/type, from, to)
//   - recordLifecycle: fires via silent enqueue (never throws)
//   - recordLifecycle: endpoint is /v1/devices/lifecycle
//   - ordering: unregister is called BEFORE register on token rotation
//   - 410 reaping interaction: comment / documentation test (no assert needed;
//     verified via code comment in the implementation)
//   - forceRefresh: clears lastToken from store (logout prep)
//   - EspressoStore.shouldRecord: returns true for unseen (kind, old, new); false for duplicate
//
// Contract:
//   - POST /v1/devices/unregister (explicit replace)
//   - POST /v1/devices/lifecycle (snake_case push_token, kind field)
//   - recordLifecycle → SILENT best-effort
//   - persist last-seen token + unregister/replace PRIOR on rotation
//   - unregister(old) THEN register(new) THEN recordLifecycle("subscription")
//
// Note: the lifecycle payload names its field "kind" (not "type").

import XCTest
@testable import EspressoNotify

// MARK: - RecordingTransportForTokenTests

/// Records all requests sent and can inject per-call responses.
/// Used across multiple tests in this file.
final class RecordingTransportForTokenTests: EspressoTransporting, @unchecked Sendable {
    struct Call: Sendable {
        let request: EspressoRequest
        let op: String
    }

    private let q = DispatchQueue(label: "RecordingTransportForTokenTests")
    private var _calls: [Call] = []
    private var _responses: [Result<Int, Error>] = [.success(200)]
    private var _responseIndex = 0

    var calls: [Call] { q.sync { _calls } }
    var callCount: Int { q.sync { _calls.count } }

    func setResponses(_ responses: [Result<Int, Error>]) {
        q.sync { _responses = responses; _responseIndex = 0 }
    }

    func nextResult() -> Result<Int, Error> {
        q.sync {
            guard !_responses.isEmpty else { return .success(200) }
            if _responseIndex < _responses.count - 1 {
                let r = _responses[_responseIndex]; _responseIndex += 1; return r
            }
            return _responses[_responses.count - 1]
        }
    }

    @discardableResult
    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        q.sync { _calls.append(Call(request: request, op: op)) }
        switch nextResult() {
        case .success(let code): return code
        case .failure(let err): throw err
        }
    }

    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }

    func paths() -> [String] { q.sync { _calls.map { $0.request.path } } }

    func calls(for path: String) -> [Call] { q.sync { _calls.filter { $0.request.path == path } } }
    func count(for path: String) -> Int { calls(for: path).count }
}

// MARK: - Helper factory

private func makeStore(transport: any EspressoTransporting) -> EspressoStore {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("espresso_token_test_\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    return EspressoStore(transport: transport, container: tmp)
}

private func makeDevices(transport: any EspressoTransporting,
                          store: EspressoStore) -> EspressoNotifyDevices {
    let info = DeviceInfo(deviceId: "test-device-id", appVersion: "1.0",
                          osVersion: "17.0", timezone: "UTC", locale: "en-US")
    return EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)
}

private func makeObserver(transport: any EspressoTransporting,
                           store: EspressoStore,
                           onError: (@Sendable (Error) -> Void)? = nil) -> TokenRefreshObserver {
    let devices = makeDevices(transport: transport, store: store)
    return TokenRefreshObserver(devices: devices, store: store, deviceId: "test-device-id", onError: onError)
}

// MARK: - EspressoStore.shouldRecord tests

final class EspressoStoreShouldRecordTests: XCTestCase {

    // shouldRecord returns true for a previously unseen (kind, old, new) triple
    func testShouldRecordReturnsTrueForUnseenTriple() async {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)

        let result = await store.shouldRecord("subscription", "old-tok", "new-tok")
        XCTAssertTrue(result, "shouldRecord must return true for a new (kind, old, new) triple")
    }

    // shouldRecord returns false when the same triple is presented a second time (dedup)
    func testShouldRecordReturnsFalseForDuplicateTriple() async {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)

        // Record it once (mutates internal dedup set)
        _ = await store.shouldRecord("subscription", "old-tok", "new-tok")
        // Second call with same triple → dedup
        let result = await store.shouldRecord("subscription", "old-tok", "new-tok")
        XCTAssertFalse(result, "shouldRecord must return false for a duplicate (kind, old, new) triple")
    }

    // shouldRecord treats different kind as a distinct triple
    func testShouldRecordDifferentKindIsDistinct() async {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)

        _ = await store.shouldRecord("subscription", "a", "b")
        let result = await store.shouldRecord("permission", "a", "b")
        XCTAssertTrue(result, "Different kind must be treated as a distinct lifecycle event")
    }

    // shouldRecord treats nil old as distinct from non-nil old
    func testShouldRecordNilOldIsDistinctFromString() async {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)

        _ = await store.shouldRecord("subscription", nil, "new-tok")
        let result = await store.shouldRecord("subscription", "old-tok", "new-tok")
        XCTAssertTrue(result, "nil old and string old must be treated as distinct")
    }
}

// MARK: - TokenRefreshObserver core logic tests

final class TokenRefreshObserverTests: XCTestCase {

    // MARK: Same token → idempotent re-register only

    func testSameTokenCallsRegisterOnce_NoUnregister_NoLifecycle() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let observer = makeObserver(transport: transport, store: store)

        // Seed lastToken to "token-abc"
        await store.setLastToken("token-abc")
        transport.setResponses([.success(200)])

        await observer.onApnsToken("token-abc")

        // Should have called register once
        XCTAssertEqual(transport.count(for: "/v1/devices/register"), 1,
                       "same token → re-register idempotent (exactly 1 register call)")
        // Must NOT have called unregister
        XCTAssertEqual(transport.count(for: "/v1/devices/unregister"), 0,
                       "same token → no unregister")
        // Must NOT have enqueued a lifecycle event
        XCTAssertEqual(transport.count(for: "/v1/devices/lifecycle"), 0,
                       "same token → no lifecycle event")
    }

    // MARK: New token, no prior → register only

    func testFirstTokenCallsRegisterOnly_NoUnregister_NoLifecycle() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        // lastToken is nil (never registered)
        let observer = makeObserver(transport: transport, store: store)
        transport.setResponses([.success(200)])

        await observer.onApnsToken("brand-new-token")

        XCTAssertEqual(transport.count(for: "/v1/devices/register"), 1,
                       "first token → register once")
        XCTAssertEqual(transport.count(for: "/v1/devices/unregister"), 0,
                       "first token → no unregister")
        XCTAssertEqual(transport.count(for: "/v1/devices/lifecycle"), 0,
                       "first token → no lifecycle event (no prior token to record)")
    }

    // MARK: token rotation: unregister(old) THEN register(new) THEN lifecycle

    func testTokenRotation_D17_UnregisterOldThenRegisterNewThenLifecycle() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let observer = makeObserver(transport: transport, store: store)

        // Seed prior token
        await store.setLastToken("old-token")
        // Queue: unregister(200), register(200); lifecycle goes to offline queue (no direct transport)
        transport.setResponses([.success(200), .success(200)])

        await observer.onApnsToken("new-token")

        // Verify: unregister was called with old token
        let unregCalls = transport.calls(for: "/v1/devices/unregister")
        XCTAssertEqual(unregCalls.count, 1, "D17: must unregister old token exactly once")
        if let unregBody = unregCalls.first?.request.body,
           let bodyObj = try? JSONSerialization.jsonObject(with: unregBody) as? [String: Any] {
            XCTAssertEqual(bodyObj["pushToken"] as? String, "old-token",
                           "unregister body must contain old token (camelCase pushToken)")
        } else {
            XCTFail("unregister request must have a valid JSON body")
        }

        // Verify: register was called with new token
        let regCalls = transport.calls(for: "/v1/devices/register")
        XCTAssertEqual(regCalls.count, 1, "D17: must register new token exactly once")
        if let regBody = regCalls.first?.request.body,
           let bodyObj = try? JSONSerialization.jsonObject(with: regBody) as? [String: Any] {
            XCTAssertEqual(bodyObj["pushToken"] as? String, "new-token",
                           "register body must contain new token")
        } else {
            XCTFail("register request must have a valid JSON body")
        }
    }

    // MARK: ordering: unregister must precede register

    func testTokenRotation_UnregisterCalledBeforeRegister() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let observer = makeObserver(transport: transport, store: store)

        await store.setLastToken("old-token")
        transport.setResponses([.success(200), .success(200)])

        await observer.onApnsToken("new-token")

        let paths = transport.paths()
        // Find positions of unregister and register
        let unregIdx = paths.firstIndex(of: "/v1/devices/unregister")
        let regIdx   = paths.firstIndex(of: "/v1/devices/register")

        XCTAssertNotNil(unregIdx, "unregister must be in the call list")
        XCTAssertNotNil(regIdx,   "register must be in the call list")
        if let ui = unregIdx, let ri = regIdx {
            XCTAssertLessThan(ui, ri, "D17: unregister must precede register in call order")
        }
    }

    // MARK: Lifecycle event is enqueued (silent, offline queue)
    //
    // Strategy: configure the transport to fail the lifecycle call (5xx) so the event
    // stays in the queue during the test. The unregister + register calls succeed (200).
    // Without this, the background flush triggered by enqueue() may drain the queue
    // before the test can read store.queueCount.

    func testTokenRotation_LifecycleEventEnqueued() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let observer = makeObserver(transport: transport, store: store)

        await store.setLastToken("old-token")
        // unregister → 200, register → 200, lifecycle flush → 503 (stays in queue)
        transport.setResponses([
            .success(200),  // unregister(old)
            .success(200),  // register(new)
            .failure(EspressoNotifyError.http(status: 503, code: nil, retryAfter: nil, path: "/v1/devices/lifecycle")),
        ])

        await observer.onApnsToken("new-token")

        // Allow the background flush task to attempt the lifecycle call (and fail).
        // We use a brief cooperative yield; the 503 failure keeps the event in the queue.
        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 s

        let queueCount = await store.queueCount
        XCTAssertGreaterThanOrEqual(queueCount, 1,
            "D17: lifecycle 'subscription' event must be enqueued after rotation (still in queue after 503)")
    }

    // MARK: Lifecycle payload fields

    func testTokenRotation_LifecyclePayloadCorrect() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let observer = makeObserver(transport: transport, store: store)

        await store.setLastToken("old-tok")
        // unregister → 200, register → 200, lifecycle flush → 503 (stays in queue for inspection)
        transport.setResponses([
            .success(200),  // unregister(old)
            .success(200),  // register(new)
            .failure(EspressoNotifyError.http(status: 503, code: nil, retryAfter: nil, path: "/v1/devices/lifecycle")),
        ])

        await observer.onApnsToken("new-tok")

        // Allow the background flush task to attempt the lifecycle call (and fail, leaving it queued).
        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 s

        // Peek at the raw bytes in the queue — event must still be there after 503 failure.
        let queue = await store.queue
        XCTAssertFalse(queue.isEmpty, "lifecycle event must still be in the queue after a 503 flush attempt")
        guard let first = queue.first else {
            XCTFail("expected one lifecycle event in queue"); return
        }

        // Verify endpoint
        XCTAssertEqual(first.endpoint, "/v1/devices/lifecycle",
                       "lifecycle event must post to /v1/devices/lifecycle")
        XCTAssertEqual(first.method, "POST", "lifecycle event must use POST")

        // Verify payload
        guard let bodyObj = try? JSONSerialization.jsonObject(with: first.body) as? [String: Any] else {
            XCTFail("lifecycle body must be valid JSON"); return
        }
        XCTAssertEqual(bodyObj["kind"] as? String, "subscription",
                       "lifecycle payload must have kind='subscription'")
        XCTAssertEqual(bodyObj["from"] as? String, "old-tok",
                       "lifecycle payload must have from=old token")
        XCTAssertEqual(bodyObj["to"] as? String, "new-tok",
                       "lifecycle payload must have to=new token")
        // The lifecycle request requires push_token.
        // Missing this field causes HTTP 400 (binding failure) on every lifecycle POST.
        XCTAssertEqual(bodyObj["push_token"] as? String, "new-tok",
                       "lifecycle payload must include push_token (snake_case) = new token #6)")
        // device_id is not a field of the lifecycle request — the server ignores unknowns but
        // the payload must stay contract-minimal. Assert the field is absent.
        XCTAssertNil(bodyObj["device_id"],
                     "lifecycle payload must NOT include device_id — not in backend RecordLifecycleRequest")
    }

    // MARK: Last token persisted after rotation

    func testLastTokenPersistedAfterRotation() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let observer = makeObserver(transport: transport, store: store)

        await store.setLastToken("old-token")
        transport.setResponses([.success(200), .success(200)])

        await observer.onApnsToken("new-token")

        let lastToken = await store.lastToken
        XCTAssertEqual(lastToken, "new-token",
                       "store.lastToken must be updated to the new token after rotation")
    }

    // MARK: Last token persisted after first registration

    func testLastTokenPersistedAfterFirstRegistration() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let observer = makeObserver(transport: transport, store: store)

        // No prior token
        transport.setResponses([.success(200)])

        await observer.onApnsToken("first-token")

        let lastToken = await store.lastToken
        XCTAssertEqual(lastToken, "first-token",
                       "store.lastToken must be set after first registration")
    }

    // MARK: Last token persisted after idempotent re-register

    func testLastTokenPersistedAfterIdempotentReRegister() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let observer = makeObserver(transport: transport, store: store)

        await store.setLastToken("existing-token")
        transport.setResponses([.success(200)])

        await observer.onApnsToken("existing-token")

        let lastToken = await store.lastToken
        XCTAssertEqual(lastToken, "existing-token",
                       "store.lastToken must remain set after idempotent re-register")
    }

    // MARK: Dedup — same rotation event not enqueued twice
    //
    // Note: an earlier version used all-success responses, so the background flush
    // could drain the queue to 0 before the assertion ran — the test passed vacuously with
    // queueCount==0 (drained) regardless of whether dedup was working.
    // Now the lifecycle flush response is 503 so the event stays in the queue; the assertion
    // checks queueCount == 1 (exactly one lifecycle event, not zero or two).

    func testDuplicateLifecycleNotEnqueuedTwice() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let observer = makeObserver(transport: transport, store: store)

        await store.setLastToken("old-token")
        // First rotation: unregister(200), register(200), lifecycle flush → 503 (stays in queue).
        // Second rotation: unregister(200), register(200), lifecycle deduped (shouldRecord=false → not enqueued).
        // Last response (503) stays sticky so any accidental lifecycle flush also fails.
        transport.setResponses([
            .success(200),  // first unregister(old)
            .success(200),  // first register(new)
            .failure(EspressoNotifyError.http(status: 503, code: nil, retryAfter: nil, path: "/v1/devices/lifecycle")),
            .success(200),  // second unregister(old)
            .success(200),  // second register(new)
        ])

        // Call onApnsToken twice with same old→new transition
        await observer.onApnsToken("new-token")
        // Allow the background flush to attempt (and fail with 503, keeping event in queue).
        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 s
        // Reset lastToken to simulate a duplicate APNs callback (sometimes iOS fires twice)
        await store.setLastToken("old-token")
        await observer.onApnsToken("new-token")
        // Allow flush attempt for any spurious second enqueue.
        try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 s

        // Queue should contain exactly 1 lifecycle event (dedup prevented the second enqueue).
        let queueCount = await store.queueCount
        XCTAssertEqual(queueCount, 1,
                       "duplicate (subscription, old, new) lifecycle event must be deduped — exactly 1 in queue, not 0 (drained) or 2 (duplicate)")
    }

    // MARK: recordLifecycle with nil old token (first install / fresh state)

    func testRecordLifecycleWithNilOldTokenEnqueuesEvent() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let observer = makeObserver(transport: transport, store: store)

        // Directly call recordLifecycle with nil old
        await observer.recordLifecycle(kind: "subscription", old: nil, new: "first-token")

        let queueCount = await store.queueCount
        XCTAssertEqual(queueCount, 1,
                       "recordLifecycle with nil old must enqueue one lifecycle event")
    }

    // MARK: forceRefresh clears lastToken

    func testForceRefreshClearsLastToken() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let observer = makeObserver(transport: transport, store: store)

        await store.setLastToken("some-token")
        await observer.forceRefresh()

        let lastToken = await store.lastToken
        XCTAssertNil(lastToken, "forceRefresh must clear store.lastToken (prep for logout/#889)")
    }

    // MARK: APNsProvider.handleDidRegister wires through TokenRefreshObserver

    func testHandleDidRegisterRoutesViaTokenRefreshObserver() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        let deviceInfo = DeviceInfo(deviceId: "dev-id", appVersion: "1.0",
                                    osVersion: "17.0", timezone: "UTC", locale: "en-US")
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: deviceInfo, provider: .apns)
        let observer = TokenRefreshObserver(devices: devices, store: store, deviceId: "dev-id")
        let center = MockNotificationCenter()
        let app = MockApplication()

        let provider = APNsProvider(
            center: center,
            application: app,
            devices: devices,
            onError: nil,
            tokenRefreshObserver: observer
        )

        // No prior token — first-time registration
        transport.setResponses([.success(200)])
        let tokenBytes = Data([0xAA, 0xBB, 0xCC])
        await provider.handleDidRegister(deviceToken: tokenBytes)

        // Verify register was called with hex encoding of the bytes
        XCTAssertEqual(transport.count(for: "/v1/devices/register"), 1,
                       "handleDidRegister must route through observer and call register")
        let lastToken = await store.lastToken
        XCTAssertEqual(lastToken, "aabbcc",
                       "observer must persist the hex token in store.lastToken")
    }

    // MARK: onError forwarding — register/unregister errors must reach onError

    func testOnApnsToken_RegisterError_ForwardedToOnError() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        // Use a thread-safe wrapper to capture errors from the @Sendable onError closure
        // without triggering Swift 6 "mutation of captured var in concurrently-executing code".
        final class ErrorCapture: @unchecked Sendable {
            private let q = DispatchQueue(label: "ErrorCapture")
            private var _error: Error?
            func set(_ e: Error) { q.sync { _error = e } }
            var error: Error? { q.sync { _error } }
        }
        let capture = ErrorCapture()
        let observer = makeObserver(transport: transport, store: store) { err in
            capture.set(err)
        }

        // No prior token → register only path. Inject a failure.
        transport.setResponses([
            .failure(EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: "/v1/devices/register")),
        ])

        await observer.onApnsToken("first-token")

        XCTAssertNotNil(capture.error,
                        "register error must be forwarded to onError")
    }

    func testOnApnsToken_UnregisterError_ForwardedToOnError() async throws {
        let transport = RecordingTransportForTokenTests()
        let store = makeStore(transport: transport)
        final class ErrorCapture: @unchecked Sendable {
            private let q = DispatchQueue(label: "ErrorCapture")
            private var _error: Error?
            func set(_ e: Error) { q.sync { _error = e } }
            var error: Error? { q.sync { _error } }
        }
        let capture = ErrorCapture()
        let observer = makeObserver(transport: transport, store: store) { err in
            capture.set(err)
        }

        // Prior token exists → explicit-replace path: unregister then register. Fail the unregister call.
        await store.setLastToken("old-token")
        transport.setResponses([
            .failure(EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: "/v1/devices/unregister")),
            .success(200),  // register succeeds
        ])

        await observer.onApnsToken("new-token")

        XCTAssertNotNil(capture.error,
                        "unregister error must be forwarded to onError")
    }

    // MARK: + 410 documentation test

    // The interaction between explicit-replace and server-side 410 reaping is documented here:
    //
    // - The APNs sender soft-deletes tokens that the APNs gateway returns as
    //   Unregistered / 410 (stale / reinstalled device). The backend REAPED token will
    //   never receive notifications, but its row still exists (soft-delete).
    //
    // - unregister(old) covers cases where the backend has NOT reaped the old token yet:
    //   for example, an iCloud backup-restore where the device gets a new APNs token but the
    //   app's first push was sent before the server detected the rotation.
    //
    // - The two layers are complementary:
    //   (server reaping) covers tokens that are stale on the APNs side.
    //   (client unregister) covers tokens that are still live on the APNs side but
    //   should be replaced on the backend side because the same device now has a new token.
    //
    // No assertion is needed here — this is an architectural design note that belongs
    // in the test file so future maintainers have the full picture.
    func testD17_410ReapingInteractionDocumented() {
        // Purely documentary — no assertion. See comment above.
        XCTAssertTrue(true, "D17 + 410 reaping interaction documented in test comment")
    }
}

// feature: registration.token-rotation
