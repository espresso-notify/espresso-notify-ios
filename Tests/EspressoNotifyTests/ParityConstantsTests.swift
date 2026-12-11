// The iOS SDK behaves as the shared constants say.
//
// Every number comes from Fixtures/parity/constants.json through ParityConstants, never from a literal here.
//
//   - the keys that apply to iOS
//   - retry: tries in all, the Retry-After cap and its jitter
//   - the offline queue: cap, and how long an event is kept
//   - batching: events per request, the spread window
//   - metadata: the byte limit
//   - taps kept while no handler exists
//   - consent: events buffered while consent is missing
//   - action_id: the longest id that travels
//   - gestures: the event names of body, button and dismissal
//
// feature: queue.retry
// feature: queue.offline
// feature: tracking.batching
// feature: metadata.size-limit
// feature: tracking.pending-taps
// feature: privacy.consent
// feature: tracking.tap-semantics

import XCTest
@testable import EspressoNotify

final class ParityConstantsTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_parity_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    func testPC1_theKeysThatApplyToIos() throws {
        XCTAssertEqual(try ParityConstants.keys(), [
            "action_id.max_length", "batch.max_events", "batch.window_seconds", "consent.buffer_events",
            "gesture_events", "metadata.max_bytes", "queue.max_events", "queue.retention_hours",
            "retry.attempts", "retry_after.cap_seconds", "retry_after.jitter_ratio", "silent_push.queue_max",
            "silent_push.queue_ttl_ms", "taps.pending_max",
        ])
    }

    func testPC10_silentPushQueueNumbers() throws {
        XCTAssertEqual(try ParityConstants.int("silent_push.queue_max"), 10)
        XCTAssertEqual(try ParityConstants.int("silent_push.queue_ttl_ms"), 60000)
    }

    func testPC2_retry() throws {
        XCTAssertEqual(RetryPolicy.standard.maxAttempts, try ParityConstants.int("retry.attempts"))
        XCTAssertEqual(QueueClassifier.retryAfterCap, try ParityConstants.double("retry_after.cap_seconds"), accuracy: 0.0001)
        XCTAssertEqual(QueueClassifier.retryAfterJitter, try ParityConstants.double("retry_after.jitter_ratio"), accuracy: 0.0001)
    }

    func testPC3_theQueueHoldsQueueMaxEventsAndKeepsThemForTheRetention() async throws {
        let store = EspressoStore(transport: ScriptedTransport(), container: tempDir)
        let cap = await store.maxQueue
        XCTAssertEqual(cap, try ParityConstants.int("queue.max_events"))
        XCTAssertEqual(QueueClassifier.maxAge, try ParityConstants.double("queue.retention_hours") * 3600, accuracy: 0.0001)
    }

    func testPC4_batching() throws {
        XCTAssertEqual(TrackBatch.maxEvents, try ParityConstants.int("batch.max_events"))
        XCTAssertEqual(TrackBatch.spreadWindow, try ParityConstants.double("batch.window_seconds"), accuracy: 0.0001)
    }

    func testPC5_metadataTakesTheLimitAndRefusesOneByteMore() throws {
        let limit = try ParityConstants.int("metadata.max_bytes")
        XCTAssertEqual(EspressoNotifyDevices.maxMetadataBytes, limit)
        // {"k":"aaa…"} is 8 bytes of frame plus the padding.
        func padded(_ size: Int) -> [String: Any] { ["k": String(repeating: "a", count: size - #"{"k":""}"#.utf8.count)] }
        XCTAssertNoThrow(try EspressoNotifyDevices.validateMetadata(padded(limit), operation: "parity"))
        XCTAssertThrowsError(try EspressoNotifyDevices.validateMetadata(padded(limit + 1), operation: "parity"))
    }

    func testPC6_tapsKeptWhileNoHandlerExists() throws {
        XCTAssertEqual(NotificationOpenDispatcher.pendingLimit, try ParityConstants.int("taps.pending_max"))
    }

    func testPC7_consentBuffersConsentBufferEventsAndDropsTheOldest() async throws {
        let store = EspressoStore(transport: ScriptedTransport(), container: tempDir, onError: nil, requireConsent: true, keychainStore: nil)
        let buffer = try ParityConstants.int("consent.buffer_events")
        for i in 0..<(buffer + 1) {
            await store.enqueue(endpoint: "/v1/notifications/track", body: Data("event\(i)".utf8))
        }
        let held = await store.consentPendingCount
        XCTAssertEqual(held, buffer)
    }

    func testPC8_anActionIdOfTheLongestLengthTravelsAndOneMoreDoesNot() throws {
        let max = try ParityConstants.int("action_id.max_length")
        XCTAssertTrue(EventValidation.isValidActionId(String(repeating: "a", count: max)))
        XCTAssertFalse(EventValidation.isValidActionId(String(repeating: "a", count: max + 1)))
    }

    func testPC9_gestureEventNames() async throws {
        let gestures = try ParityConstants.gestures()
        let transport = ScriptedTransport()
        transport.script("/v1/notifications/track", Array(repeating: .failure(URLError(.notConnectedToInternet)), count: 20))
        let store = EspressoStore(transport: transport, container: tempDir)
        await store.setLastToken("parity-token")
        let tracker = EventTracker(store: store)

        tracker.trackOpen(1)
        tracker.trackClick(2, action: "reply")
        tracker.trackDismissed(3)

        var queued: [[String: Any]] = []
        let deadline = Date().addingTimeInterval(3)
        while queued.count < 3 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
            queued = await store.queue.compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
        }
        func event(_ id: Int) -> String? { queued.first { $0["notification_id"] as? Int == id }?["event"] as? String }
        XCTAssertEqual(event(1), gestures["body"])
        XCTAssertEqual(event(2), gestures["button"])
        XCTAssertEqual(event(3), gestures["dismiss"])
    }
}

// feature: queue.cap
