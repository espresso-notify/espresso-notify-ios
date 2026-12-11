// LifecycleTracker: recordLifecycle (permission/subscription/identity)
// → POST /v1/devices/lifecycle. TDD: failing tests first.
//
// Coverage:
//   - recordPermissionLifecycle: enqueues "permission" lifecycle when status changes
//   - recordPermissionLifecycle: NO-OP when old == new (dedup)
//   - recordPermissionLifecycle: uses "undetermined"/"granted"/"denied" string values
//   - recordIdentityLifecycle: enqueues "identity" lifecycle on identify()
//   - recordIdentityLifecycle: enqueues "identity" lifecycle on unregister (to = "anonymous")
//   - recordIdentityLifecycle: NO-OP when old == new (dedup)
//   - recordLifecycle (common): hits /v1/devices/lifecycle NOT /v1/devices/session
//   - recordLifecycle (common): payload has kind, push_token (snake_case), from, to
//   - recordLifecycle (common): SILENT — never throws, never propagates errors
//   - Consolidation: TokenRefreshObserver.recordLifecycle and LifecycleTracker.recordLifecycle
//     use the same queue path (/v1/devices/lifecycle)
//   - Foreground permission check wires up: re-reads status, records only on change
//   - Permission status "provisional" maps to "granted" in lifecycle event
//
// Contract:
//   - POST /v1/devices/lifecycle (kind, push_token, from, to)
//   - recordLifecycle → SILENT best-effort
//   - the lifecycle route vs the session route (a DIFFERENT endpoint)

import XCTest
@testable import EspressoNotify

// MARK: - Helpers

private func makeStore(transport: any EspressoTransporting = BlockingLifecycleTransport()) -> EspressoStore {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("LifecycleTrackerTests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return EspressoStore(transport: transport, container: dir)
}

/// Transport that always blocks (5xx) so enqueued events stay in the queue for inspection.
final class BlockingLifecycleTransport: EspressoTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(path: String, body: Data?)] = []

    var calls: [(path: String, body: Data?)] { lock.withLock { _calls } }

    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        lock.withLock { _calls.append((request.path, request.body)) }
        throw EspressoNotifyError.http(status: 503, code: nil, retryAfter: nil, path: request.path)
    }

    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }
}

// MARK: - LifecycleTracker tests

final class LifecycleTrackerTests: XCTestCase {

    // MARK: - Permission lifecycle

    // recordPermissionLifecycle enqueues an event when status changes (undetermined → granted)
    func testRecordPermissionLifecycle_StatusChange_EnqueuesEvent() async {
        let transport = BlockingLifecycleTransport()
        let store = makeStore(transport: transport)
        let tracker = LifecycleTracker(store: store)

        // Set a known push token so payload has a non-empty push_token
        await store.setLastToken("test-push-token")

        await tracker.recordPermissionLifecycle(old: "undetermined", new: "granted")

        // Allow the background flush Task to attempt (and fail — 503 keeps it in queue)
        try? await Task.sleep(nanoseconds: 50_000_000)

        let count = await store.queueCount
        XCTAssertEqual(count, 1,
                       "permission change must enqueue exactly one lifecycle event")
    }

    // recordPermissionLifecycle is a NO-OP when old == new (dedup)
    func testRecordPermissionLifecycle_SameStatus_NoOp() async {
        let transport = BlockingLifecycleTransport()
        let store = makeStore(transport: transport)
        let tracker = LifecycleTracker(store: store)

        await store.setLastToken("test-push-token")
        await tracker.recordPermissionLifecycle(old: "granted", new: "granted")

        try? await Task.sleep(nanoseconds: 50_000_000)

        let count = await store.queueCount
        XCTAssertEqual(count, 0,
                       "same permission status → no lifecycle event (dedup old==new)")
    }

    // recordPermissionLifecycle payload must use kind="permission" and correct from/to strings
    func testRecordPermissionLifecycle_PayloadCorrect() async {
        let transport = BlockingLifecycleTransport()
        let store = makeStore(transport: transport)
        let tracker = LifecycleTracker(store: store)

        await store.setLastToken("my-push-token")
        await tracker.recordPermissionLifecycle(old: "undetermined", new: "denied")

        try? await Task.sleep(nanoseconds: 50_000_000)

        let queue = await store.queue
        guard let first = queue.first else {
            XCTFail("expected one lifecycle event in queue"); return
        }

        XCTAssertEqual(first.endpoint, "/v1/devices/lifecycle",
                       "permission lifecycle must post to /v1/devices/lifecycle (NOT /v1/devices/session)")
        XCTAssertEqual(first.method, "POST")

        guard let bodyObj = try? JSONSerialization.jsonObject(with: first.body) as? [String: Any] else {
            XCTFail("body must be valid JSON"); return
        }

        XCTAssertEqual(bodyObj["kind"] as? String, "permission",
                       "kind must be 'permission'")
        XCTAssertEqual(bodyObj["push_token"] as? String, "my-push-token",
                       "push_token (snake_case) must be the current push token")
        XCTAssertEqual(bodyObj["from"] as? String, "undetermined",
                       "from must be old permission status")
        XCTAssertEqual(bodyObj["to"] as? String, "denied",
                       "to must be new permission status")
    }

    // Permission status "provisional" maps to "granted" in lifecycle event
    //
    // APNsProvider.mapAuthorizationStatus maps .provisional → .granted (same as .authorized).
    // The LifecycleTracker receives the already-mapped string, so "provisional" never reaches
    // the payload; the end-to-end value is "granted". This test verifies the full path:
    // mapAuthorizationStatus(.provisional) → "granted" → recordPermissionLifecycle → payload.to == "granted".
    func testPermissionLifecycle_ProvisionalMapsToGranted_EndToEnd() async {
        let transport = BlockingLifecycleTransport()
        let store = makeStore(transport: transport)
        let tracker = LifecycleTracker(store: store)

        await store.setLastToken("prov-tok")

        // APNsProvider.mapAuthorizationStatus maps .provisional → .granted
        let mapped = APNsProvider.mapAuthorizationStatus(.provisional)
        XCTAssertEqual(mapped, .granted,
                       ".provisional must map to .granted (APNsProvider.mapAuthorizationStatus)")

        // The lifecycle event therefore uses "granted" as the status string, not "provisional"
        await tracker.recordPermissionLifecycle(old: "undetermined", new: mapped.rawValue)
        try? await Task.sleep(nanoseconds: 50_000_000)

        let queue = await store.queue
        guard let first = queue.first,
              let body = try? JSONSerialization.jsonObject(with: first.body) as? [String: Any] else {
            XCTFail("expected one lifecycle event in queue"); return
        }

        XCTAssertEqual(body["to"] as? String, "granted",
                       "provisional UNAuthorizationStatus must produce 'granted' in lifecycle payload (not 'provisional')")
        XCTAssertEqual(body["from"] as? String, "undetermined")
    }

    // recordPermissionLifecycle with nil old (first check ever)
    func testRecordPermissionLifecycle_NilOld_EnqueuesEvent() async {
        let transport = BlockingLifecycleTransport()
        let store = makeStore(transport: transport)
        let tracker = LifecycleTracker(store: store)

        await store.setLastToken("tok")
        await tracker.recordPermissionLifecycle(old: nil, new: "granted")

        try? await Task.sleep(nanoseconds: 50_000_000)

        let count = await store.queueCount
        XCTAssertEqual(count, 1,
                       "nil old → new should enqueue (first-time permission tracking)")
    }

    // MARK: - Identity lifecycle

    // recordIdentityLifecycle enqueues "identity" kind on user identification
    func testRecordIdentityLifecycle_OnIdentify_EnqueuesEvent() async {
        let transport = BlockingLifecycleTransport()
        let store = makeStore(transport: transport)
        let tracker = LifecycleTracker(store: store)

        await store.setLastToken("push-tok")
        // nil → "user123" (anonymous → identified)
        await tracker.recordIdentityLifecycle(old: nil, new: "user123")

        try? await Task.sleep(nanoseconds: 50_000_000)

        let count = await store.queueCount
        XCTAssertEqual(count, 1,
                       "identify transition must enqueue one identity lifecycle event")
    }

    // recordIdentityLifecycle payload: kind="identity", external_id, push_token, from, to
    func testRecordIdentityLifecycle_PayloadCorrect() async {
        let transport = BlockingLifecycleTransport()
        let store = makeStore(transport: transport)
        let tracker = LifecycleTracker(store: store)

        await store.setLastToken("tok-abc")
        await tracker.recordIdentityLifecycle(old: nil, new: "user-42")

        try? await Task.sleep(nanoseconds: 50_000_000)

        let queue = await store.queue
        guard let first = queue.first else {
            XCTFail("expected identity event in queue"); return
        }

        XCTAssertEqual(first.endpoint, "/v1/devices/lifecycle")

        guard let bodyObj = try? JSONSerialization.jsonObject(with: first.body) as? [String: Any] else {
            XCTFail("body must be valid JSON"); return
        }

        XCTAssertEqual(bodyObj["kind"] as? String, "identity",
                       "kind must be 'identity'")
        XCTAssertEqual(bodyObj["push_token"] as? String, "tok-abc",
                       "push_token must be current push token")
        XCTAssertEqual(bodyObj["to"] as? String, "user-42",
                       "to must be new external_id")
        XCTAssertNil(bodyObj["from"],
                     "from must be nil/absent when old is nil (first identification)")
    }

    // recordIdentityLifecycle on logout (identified → anonymous)
    func testRecordIdentityLifecycle_OnLogout_EnqueuesAnonymousEvent() async {
        let transport = BlockingLifecycleTransport()
        let store = makeStore(transport: transport)
        let tracker = LifecycleTracker(store: store)

        await store.setLastToken("push-tok")
        // "user123" → nil (logout → anonymous)
        await tracker.recordIdentityLifecycle(old: "user123", new: nil)

        try? await Task.sleep(nanoseconds: 50_000_000)

        let count = await store.queueCount
        XCTAssertEqual(count, 1, "logout must enqueue one identity lifecycle event")

        let queue = await store.queue
        guard let first = queue.first,
              let bodyObj = try? JSONSerialization.jsonObject(with: first.body) as? [String: Any] else {
            XCTFail("expected event with valid body"); return
        }

        XCTAssertEqual(bodyObj["from"] as? String, "user123",
                       "from must be the old external_id on logout")
        // To must be present and equal to "" (not nil/absent) for
        // the unregister→anonymous transition. The backend interprets "" as anonymous.
        XCTAssertEqual(bodyObj["to"] as? String, "",
                       "to must be \"\" (empty string, not absent) for anonymous transition")
    }

    // recordIdentityLifecycle NO-OP when old == new (dedup)
    func testRecordIdentityLifecycle_SameId_NoOp() async {
        let transport = BlockingLifecycleTransport()
        let store = makeStore(transport: transport)
        let tracker = LifecycleTracker(store: store)

        await store.setLastToken("tok")
        await tracker.recordIdentityLifecycle(old: "user99", new: "user99")

        try? await Task.sleep(nanoseconds: 50_000_000)

        let count = await store.queueCount
        XCTAssertEqual(count, 0, "same identity → no lifecycle event (dedup)")
    }

    // MARK: - Silent contract

    // All lifecycle methods are SILENT (never throw, never crash)
    func testRecordPermissionLifecycle_Silent_NeverThrows() async {
        // A store with no token: the event waits for it instead of going out with an empty one.
        let store = makeStore()
        let tracker = LifecycleTracker(store: store)

        // Must not throw; must not crash; must hold exactly one event for the token.
        await tracker.recordPermissionLifecycle(old: "undetermined", new: "granted")
        try? await Task.sleep(nanoseconds: 50_000_000)

        let queued = await store.queueCount
        let waiting = await store.awaitingTokenCount
        XCTAssertEqual(queued, 0, "nothing is queued without a token")
        XCTAssertEqual(waiting, 1,
                       "recordPermissionLifecycle must hold exactly one event (not silently skip)")

        await store.setLastToken("tok-arrived")                  // the register worked
        try? await Task.sleep(nanoseconds: 50_000_000)

        let count = await store.queueCount
        XCTAssertEqual(count, 1, "the event is queued once the token arrives")
        let event = await store.queue.first
        let body = event.flatMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
        XCTAssertEqual(body?["push_token"] as? String, "tok-arrived")
        XCTAssertEqual(body?["kind"] as? String, "permission")
        XCTAssertEqual(body?["to"] as? String, "granted")
    }

    // MARK: - Endpoint: /v1/devices/lifecycle NOT /v1/devices/session

    func testRecordLifecycle_HitsLifecycleEndpoint_NotSessionEndpoint() async {
        let transport = BlockingLifecycleTransport()
        let store = makeStore(transport: transport)
        let tracker = LifecycleTracker(store: store)

        await store.setLastToken("tok")
        await tracker.recordPermissionLifecycle(old: "undetermined", new: "granted")

        try? await Task.sleep(nanoseconds: 50_000_000)

        let queue = await store.queue
        for event in queue {
            XCTAssertEqual(event.endpoint, "/v1/devices/lifecycle",
                           "lifecycle events must post to /v1/devices/lifecycle, NOT /v1/devices/session")
            XCTAssertNotEqual(event.endpoint, "/v1/devices/session",
                              "must never post to /v1/devices/session — wrong endpoint!")
        }
    }

    // MARK: - Consolidation: TokenRefreshObserver uses the same endpoint

    // Validate TokenRefreshObserver.recordLifecycle (subscription) also hits /v1/devices/lifecycle
    func testTokenRefreshObserver_SubscriptionLifecycle_SameEndpoint() async {
        let transport = BlockingLifecycleTransport()
        let store = makeStore(transport: transport)
        let deviceInfo = DeviceInfo(deviceId: "dev-id", appVersion: "1.0",
                                    osVersion: "17.0", timezone: "UTC", locale: "en-US")
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: deviceInfo, provider: .apns)
        let observer = TokenRefreshObserver(devices: devices, store: store, deviceId: "dev-id")

        await store.setLastToken("old-tok")
        // Rotation: triggers subscription lifecycle
        await observer.recordLifecycle(kind: "subscription", old: "old-tok", new: "new-tok")

        try? await Task.sleep(nanoseconds: 50_000_000)

        let queue = await store.queue
        let lifecycleEvents = queue.filter { $0.endpoint == "/v1/devices/lifecycle" }
        XCTAssertEqual(lifecycleEvents.count, 1,
                       "TokenRefreshObserver.recordLifecycle must also post to /v1/devices/lifecycle")
    }
}

// MARK: - EspressoNotifyDevices.identify / unregister integration tests for identity lifecycle

final class DevicesIdentityLifecycleTests: XCTestCase {

    private func makeTransport() -> BlockingLifecycleTransport { BlockingLifecycleTransport() }

    private func makeStore(transport: any EspressoTransporting) -> EspressoStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevicesLifecycle-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return EspressoStore(transport: transport, container: dir)
    }

    // EspressoNotifyDevices.identify should emit an "identity" lifecycle event
    func testDevicesIdentify_EmitsIdentityLifecycle() async throws {
            // Use a transport that returns 200 for identify but 503 for lifecycle (keeps it in queue)
        final class ResponsiveTransport: EspressoTransporting, @unchecked Sendable {
            private let lock = NSLock()
            private var _calls: [String] = []
            var calls: [String] { lock.withLock { _calls } }

            func send(_ request: EspressoRequest, op: String) async throws -> Int {
                lock.withLock { _calls.append(request.path) }
                if request.path.contains("lifecycle") {
                    throw EspressoNotifyError.http(status: 503, code: nil, retryAfter: nil, path: request.path)
                }
                return 200
            }
            func makeURLRequest(_ r: EspressoRequest) -> URLRequest {
                URLRequest(url: URL(string: "https://api.espressonotify.com" + r.path)!)
            }
        }

        let transport = ResponsiveTransport()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevicesIdentifyLifecycle-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = EspressoStore(transport: transport, container: dir)
        let info = DeviceInfo(deviceId: "d1", appVersion: nil, osVersion: "17.0", timezone: "UTC", locale: "en")
        await store.setLastToken("my-push-token")

        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)
        let tracker = LifecycleTracker(store: store)

        // Simulate identify: call it, then emit identity lifecycle (as EspressoNotifyDevices.identify will do)
        // After identify succeeds, the old externalId is nil → new is "user-ext-1"
        let oldId = await store.externalId
        try await devices.identify(externalId: "user-ext-1", lifecycleTracker: tracker)

        try? await Task.sleep(nanoseconds: 50_000_000)

        let queue = await store.queue
        let identityEvents = queue.filter { event in
            guard let body = try? JSONSerialization.jsonObject(with: event.body) as? [String: Any] else { return false }
            return body["kind"] as? String == "identity"
        }
        XCTAssertEqual(identityEvents.count, 1,
                       "identify must emit exactly one 'identity' lifecycle event")

        let _ = oldId  // suppress unused warning
    }

    // EspressoNotifyDevices.unregister should emit an "identity" lifecycle event (identified → anonymous)
    func testDevicesUnregister_EmitsIdentityLifecycle() async throws {
        final class ResponsiveTransport2: EspressoTransporting, @unchecked Sendable {
            func send(_ request: EspressoRequest, op: String) async throws -> Int {
                if request.path.contains("lifecycle") {
                    throw EspressoNotifyError.http(status: 503, code: nil, retryAfter: nil, path: request.path)
                }
                return 200
            }
            func makeURLRequest(_ r: EspressoRequest) -> URLRequest {
                URLRequest(url: URL(string: "https://api.espressonotify.com" + r.path)!)
            }
        }

        let transport = ResponsiveTransport2()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevicesUnregisterLifecycle-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = EspressoStore(transport: transport, container: dir)
        let info = DeviceInfo(deviceId: "d1", appVersion: nil, osVersion: "17.0", timezone: "UTC", locale: "en")
        await store.setLastToken("my-push-token")
        await store.setExternalId("user-ext-1")

        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)
        let tracker = LifecycleTracker(store: store)

        try await devices.unregister(token: "my-push-token", lifecycleTracker: tracker)

        try? await Task.sleep(nanoseconds: 50_000_000)

        let queue = await store.queue
        let identityEvents = queue.filter { event in
            guard let body = try? JSONSerialization.jsonObject(with: event.body) as? [String: Any] else { return false }
            return body["kind"] as? String == "identity"
        }
        XCTAssertEqual(identityEvents.count, 1,
                       "unregister must emit exactly one 'identity' lifecycle event")

        if let first = identityEvents.first,
           let body = try? JSONSerialization.jsonObject(with: first.body) as? [String: Any] {
            XCTAssertEqual(body["from"] as? String, "user-ext-1",
                           "from must be the old external_id")
        }
    }
}

// MARK: - Permission foreground tracking tests

final class PermissionForegroundTrackingTests: XCTestCase {

    // APNsProvider.checkAndRecordPermissionChange: when status changes, emits a lifecycle event
    func testCheckAndRecordPermissionChange_StatusChanged_EmitsLifecycle() async {
        let transport = BlockingLifecycleTransport()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PermissionTracking-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = EspressoStore(transport: transport, container: dir)
        let tracker = LifecycleTracker(store: store)

        await store.setLastToken("tok")
        // Simulate: last known status was "undetermined"; now it's "granted"
        await tracker.checkAndRecordPermissionChange(currentStatus: "granted")

        try? await Task.sleep(nanoseconds: 50_000_000)

        let count = await store.queueCount
        XCTAssertEqual(count, 1,
                       "permission change on foreground must enqueue one lifecycle event")
    }

    // checkAndRecordPermissionChange: NO-OP when status unchanged
    func testCheckAndRecordPermissionChange_StatusUnchanged_NoOp() async {
        let transport = BlockingLifecycleTransport()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PermissionTrackingNoOp-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = EspressoStore(transport: transport, container: dir)
        let tracker = LifecycleTracker(store: store)

        await store.setLastToken("tok")
        // First call sets last known to "granted"
        await tracker.checkAndRecordPermissionChange(currentStatus: "granted")
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Clear queue for second call (simulate a fresh check)
        // Second call with same status — must be NO-OP
        await tracker.checkAndRecordPermissionChange(currentStatus: "granted")
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Queue must have exactly 1 event: the first call (nil→granted) enqueues once.
        // The second call (granted→granted) hits the lastPermissionStatus guard in
        // checkAndRecordPermissionChange and is a NO-OP before even reaching recordPermissionLifecycle.
        // Using assertEqual (not LessThanOrEqual) so a failure in the first-call enqueue
        // (count == 0) is not masked by the weaker assertion.
        let count = await store.queueCount
        XCTAssertEqual(count, 1,
                       "first call must enqueue (nil→granted) and second identical call must be NO-OP")
    }
}

// feature: registration.lifecycle-events
// feature: identity.lifecycle-event
