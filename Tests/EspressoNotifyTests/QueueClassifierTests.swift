// The offline queue judges what happened to an event
// like the React Native queue does, and never sends the same event twice.
//
//   - a 4xx other than 408 and 429, and an error of the SDK, drop the event
//   - 408, 429, 5xx and a transport failure keep it
//   - a lifecycle 404 unknown_device / token_not_found is a race: kept for 4 tries in all
//   - the back-off and the Retry-After hold (values)
//   - an event expires after 3 days; an app_opened after 30 minutes
//   - through the store: delivered, dropped (and the events behind it still go), kept with a back-off
//   - Retry-After holds the queue until it ends; a forced flush goes through it
//   - expiry through the store
//   - the race through the store
//   - lifecycle events carry a unique event_id
//   - overlapping flushes send each event once; an event queued during a flush still goes
//   - the retry timer sends what failed when its back-off ends
//
// The 404 and 429 answers are the generated fixtures error_404_unknown_device.json and
// error_429_retry_after.json; the lifecycle path and event_id shape are the backend's.

import XCTest
@testable import EspressoNotify

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

final class QueueClassifierTests: XCTestCase {

    private let track = "/v1/notifications/track"
    private let lifecycle = "/v1/devices/lifecycle"

    private func http(_ status: Int, code: String? = nil, retryAfter: Int? = nil) -> Error {
        EspressoNotifyError.http(status: status, code: code, retryAfter: retryAfter, path: track)
    }


    func testQC1_aRefusalForGoodDropsTheEvent() {
        for status in [400, 401, 403, 404, 405, 409, 410, 413, 422, 451, 499] {
            XCTAssertEqual(QueueClassifier.classify(http(status), endpoint: track, attempt: 1),
                           .drop(status: status, code: nil), "HTTP \(status)")
        }
        XCTAssertEqual(QueueClassifier.classify(http(403, code: "identity_verification_failed"), endpoint: track, attempt: 1),
                       .drop(status: 403, code: "identity_verification_failed"))
        for sdk: Error in [EspressoNotifyError.consentRequired, EspressoNotifyError.notInitialized,
                           EspressoNotifyError.invalidProjectId("x")] {
            XCTAssertEqual(QueueClassifier.classify(sdk, endpoint: track, attempt: 1), .drop(status: 0, code: nil))
        }
    }

    func testQC2_aFailureThatCanPassKeepsTheEvent() {
        for status in [408, 429, 500, 502, 503, 504, 599] {
            XCTAssertEqual(QueueClassifier.classify(http(status), endpoint: track, attempt: 1),
                           .retry(retryAfter: nil, network: false, race: false), "HTTP \(status)")
        }
        XCTAssertEqual(QueueClassifier.classify(http(503, retryAfter: 30), endpoint: track, attempt: 1),
                       .retry(retryAfter: 30, network: false, race: false))
        for network: Error in [EspressoNotifyError.transport(URLError(.notConnectedToInternet)),
                               EspressoNotifyError.transport(URLError(.timedOut)),
                               URLError(.networkConnectionLost)] {
            XCTAssertEqual(QueueClassifier.classify(network, endpoint: track, attempt: 1),
                           .retry(retryAfter: nil, network: true, race: false))
        }
    }


    func testQC3_aLifecycleEventThatRacesTheRegisterIsKeptForFourTries() throws {
        let fixture = try ContractFixtures.errorAnswer("error_404_unknown_device.json")
        let code = try XCTUnwrap(fixture.bodyObject["code"] as? String)
        for attempt in 1...3 {
            XCTAssertEqual(QueueClassifier.classify(http(fixture.status, code: code), endpoint: lifecycle, attempt: attempt),
                           .retry(retryAfter: nil, network: false, race: true), "try \(attempt)")
        }
        XCTAssertEqual(QueueClassifier.classify(http(404, code: code), endpoint: lifecycle, attempt: 4),
                       .drop(status: 404, code: code), "the fourth try is the last")
        XCTAssertEqual(QueueClassifier.classify(http(404, code: "token_not_found"), endpoint: lifecycle, attempt: 1),
                       .retry(retryAfter: nil, network: false, race: true))
        // Only a lifecycle event races its register.
        XCTAssertEqual(QueueClassifier.classify(http(404, code: code), endpoint: track, attempt: 1),
                       .drop(status: 404, code: code))
        XCTAssertEqual(QueueClassifier.classify(http(404, code: "something_else"), endpoint: lifecycle, attempt: 1),
                       .drop(status: 404, code: "something_else"))
    }


    func testQC4_theBackoffDoublesFromFiveSecondsToFifteenMinutesWithHalfJitter() {
        // random 0 → half of the window, random 1 → all of it.
        let windows: [(Int, Double)] = [(1, 5), (2, 10), (3, 20), (4, 40), (8, 640), (9, 900), (30, 900)]
        for (attempts, window) in windows {
            XCTAssertEqual(QueueClassifier.backoff(afterAttempts: attempts, random: 0), window * 0.5, accuracy: 0.0001, "\(attempts)")
            XCTAssertEqual(QueueClassifier.backoff(afterAttempts: attempts, random: 1), window, accuracy: 0.0001, "\(attempts)")
        }
    }

    func testQC4b_retryAfterIsStretchedByAQuarterAndCutAtOneHour() throws {
        let fixture = try ContractFixtures.errorAnswer("error_429_retry_after.json")
        let asked = try XCTUnwrap(Int(fixture.headers["Retry-After"] ?? ""))
        XCTAssertEqual(asked, 30)
        XCTAssertEqual(QueueClassifier.retryAfterHold(seconds: asked, random: 0), 30, accuracy: 0.0001)
        XCTAssertEqual(QueueClassifier.retryAfterHold(seconds: asked, random: 1), 37.5, accuracy: 0.0001)
        XCTAssertEqual(QueueClassifier.retryAfterHold(seconds: 7200, random: 0), 3600, accuracy: 0.0001)
        XCTAssertEqual(QueueClassifier.retryAfterHold(seconds: -5, random: 0.5), 0, accuracy: 0.0001)
    }


    private func body(event: String, id: Int = 8123) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["event": event, "notification_id": id, "push_token": "tok"],
                                   options: .sortedKeys)
    }

    func testQC5_anEventExpiresAfterThreeDays() throws {
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let data = try body(event: "opened")
        let day: TimeInterval = 86_400
        XCTAssertFalse(QueueClassifier.isExpired(endpoint: track, body: data, createdAt: created, now: created.addingTimeInterval(3 * day)))
        XCTAssertTrue(QueueClassifier.isExpired(endpoint: track, body: data, createdAt: created, now: created.addingTimeInterval(3 * day + 1)))
        XCTAssertTrue(QueueClassifier.isExpired(endpoint: lifecycle, body: data, createdAt: created, now: created.addingTimeInterval(4 * day)))
    }

    func testQC5b_anAppOpenedExpiresAfterThirtyMinutes() throws {
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let opened = try body(event: "app_opened", id: 0)
        XCTAssertFalse(QueueClassifier.isExpired(endpoint: track, body: opened, createdAt: created, now: created.addingTimeInterval(30 * 60)))
        XCTAssertTrue(QueueClassifier.isExpired(endpoint: track, body: opened, createdAt: created, now: created.addingTimeInterval(30 * 60 + 1)))
        // Another event of the same age is still worth sending.
        XCTAssertFalse(QueueClassifier.isExpired(endpoint: track, body: try body(event: "opened"), createdAt: created,
                                                 now: created.addingTimeInterval(31 * 60)))
        XCTAssertFalse(QueueClassifier.isExpired(endpoint: track, body: try body(event: "received"), createdAt: created,
                                                 now: created.addingTimeInterval(3600)))
    }
}

// MARK: - Through the store

final class QueueStoreClassTests: XCTestCase {

    private let track = "/v1/notifications/track"
    private let lifecycle = "/v1/devices/lifecycle"

    private final class DropLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Error] = []
        func add(_ e: Error) { lock.withLock { items.append(e) } }
        var count: Int { lock.withLock { items.count } }
    }

    private struct Rig {
        let store: EspressoStore
        let transport: ScriptedTransport
        let clock: MutableClock
        let drops: DropLog
        let dir: URL
    }

    private func makeRig(random: Double = 0, retrySleep: @escaping @Sendable (TimeInterval) async -> Void = { _ in
        try? await Task.sleep(nanoseconds: 60_000_000_000)    // a timer that never fires within a test
    }) throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_qclass_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let transport = ScriptedTransport()
        let clock = MutableClock()
        let drops = DropLog()
        let store = EspressoStore(transport: transport, container: dir, onError: { drops.add($0) },
                                  clock: { clock.now }, random: { random }, retrySleep: retrySleep)
        return Rig(store: store, transport: transport, clock: clock, drops: drops, dir: dir)
    }

    private func body(_ event: String, id: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["event": event, "notification_id": id, "push_token": "tok"],
                                   options: .sortedKeys)
    }

    private func enqueue(_ rig: Rig, _ event: String, id: Int, path: String? = nil) async throws {
        await rig.store.enqueue(endpoint: path ?? track, body: try body(event, id: id), triggerFlush: false)
    }

    private func failure(_ status: Int, code: String? = nil, retryAfter: Int? = nil, path: String = "/v1/notifications/track")
        -> Result<Int, Error> { httpFailure(status, code: code, retryAfter: retryAfter, path: path) }


    func testQS1_deliveredDroppedAndKept() async throws {
        let rig = try makeRig()
        try await enqueue(rig, "opened", id: 1)
        try await enqueue(rig, "clicked", id: 2)
        try await enqueue(rig, "dismissed", id: 3)
        try await enqueue(rig, "received", id: 4)
        // 1 refused for good, 2 answered 503, 3 delivered, 4 delivered
        rig.transport.script(track, [failure(422), failure(503), .success(204), .success(204)])

        await rig.store.flush()

        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 1, "only the 503 stays")
        let attempt = await rig.store.firstEventAttempt
        XCTAssertEqual(attempt, 1)
        let dropped = await rig.store.droppedCount
        XCTAssertEqual(dropped, 1)
        XCTAssertEqual(rig.drops.count, 1, "the refusal reaches onError")
        XCTAssertEqual(rig.transport.calls(to: track).count, 4, "the events behind a dropped one are still sent")
    }

    func testQS1b_aKeptEventWaitsItsBackoff() async throws {
        let rig = try makeRig(random: 0)               // back-off 2.5 s
        try await enqueue(rig, "opened", id: 1)
        rig.transport.script(track, [failure(500), .success(204)])
        await rig.store.flush()
        XCTAssertEqual(rig.transport.calls(to: track).count, 1)

        await rig.store.flush(.due)                    // the timer's pass before the back-off ends
        XCTAssertEqual(rig.transport.calls(to: track).count, 1, "not due yet")

        rig.clock.advance(2.4)
        await rig.store.flush(.due)
        XCTAssertEqual(rig.transport.calls(to: track).count, 1, "still not due")

        rig.clock.advance(0.2)
        await rig.store.flush(.due)
        XCTAssertEqual(rig.transport.calls(to: track).count, 2, "due after 2.5 s")
        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 0)
    }

    func testQS1c_aNetworkFailureEndsThePass() async throws {
        let rig = try makeRig()
        for i in 1...4 { try await enqueue(rig, "opened", id: i) }
        rig.transport.script(track, [.failure(EspressoNotifyError.transport(URLError(.notConnectedToInternet)))])
        await rig.store.flush()
        XCTAssertEqual(rig.transport.calls(to: track).count, 1, "no use trying the rest")
        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 4)
    }

    func testQS1d_threeFailuresInARowEndThePass() async throws {
        let rig = try makeRig()
        for i in 1...6 { try await enqueue(rig, "opened", id: i) }
        rig.transport.script(track, [failure(500), failure(500), failure(500), .success(204)])
        await rig.store.flush()
        XCTAssertEqual(rig.transport.calls(to: track).count, 3)
    }


    func testQS2_aRetryAfterHoldsTheQueueUntilItEnds() async throws {
        let fixture = try ContractFixtures.errorAnswer("error_429_retry_after.json")
        let asked = try XCTUnwrap(Int(fixture.headers["Retry-After"] ?? ""))
        let rig = try makeRig(random: 0)
        try await enqueue(rig, "opened", id: 1)
        try await enqueue(rig, "clicked", id: 2)
        rig.transport.script(track, [failure(fixture.status, retryAfter: asked)])

        await rig.store.flush()
        XCTAssertEqual(rig.transport.calls(to: track).count, 1, "a Retry-After ends the pass")

        rig.clock.advance(29)
        await rig.store.flush()                         // an enqueue, the foreground, the network back
        XCTAssertEqual(rig.transport.calls(to: track).count, 1, "held for the 30 s the server asked")

        await rig.store.flush(.force)                   // the app's own flush() goes through it
        XCTAssertEqual(rig.transport.calls(to: track).count, 3)
        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 0)
    }

    func testQS2b_afterTheRetryAfterTheQueueGoesAgain() async throws {
        let rig = try makeRig(random: 0)
        try await enqueue(rig, "opened", id: 1)
        rig.transport.script(track, [failure(503, retryAfter: 30), .success(204)])
        await rig.store.flush()
        rig.clock.advance(31)
        await rig.store.flush()
        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(rig.transport.calls(to: track).count, 2)
    }


    func testQS3_anExpiredEventIsDroppedUnsent() async throws {
        let rig = try makeRig()
        try await enqueue(rig, "opened", id: 1)
        rig.clock.advance(3 * 86_400 + 1)
        try await enqueue(rig, "clicked", id: 2)       // queued just now

        await rig.store.flush()

        XCTAssertEqual(rig.transport.calls(to: track).count, 1, "only the young event is sent")
        let sent = try JSONSerialization.jsonObject(with: XCTUnwrap(rig.transport.calls(to: track).first?.request.body)) as? [String: Any]
        XCTAssertEqual(sent?["event"] as? String, "clicked")
        let dropped = await rig.store.droppedCount
        XCTAssertEqual(dropped, 1)
    }

    func testQS3b_anAppOpenedOlderThanThirtyMinutesIsDroppedButAnOpenedIsNot() async throws {
        let rig = try makeRig()
        try await enqueue(rig, "app_opened", id: 0)
        try await enqueue(rig, "opened", id: 7)
        rig.clock.advance(31 * 60)

        await rig.store.flush()

        let events = try rig.transport.calls(to: track).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.request.body)) as? [String: Any])["event"] as? String
        }
        XCTAssertEqual(events, ["opened"])
        let dropped = await rig.store.droppedCount
        XCTAssertEqual(dropped, 1)
    }


    func testQS4_aLifecycleRaceIsKeptThreeTimesThenDroppedAndDoesNotBlockTheRest() async throws {
        let fixture = try ContractFixtures.errorAnswer("error_404_unknown_device.json")
        let code = try XCTUnwrap(fixture.bodyObject["code"] as? String)
        let rig = try makeRig()
        let event = try JSONSerialization.data(
            withJSONObject: ["kind": "subscription", "push_token": "tok", "from": "a", "to": "b"], options: .sortedKeys)
        await rig.store.enqueue(endpoint: lifecycle, body: event, triggerFlush: false)
        try await enqueue(rig, "opened", id: 1)
        rig.transport.script(lifecycle, Array(repeating: failure(fixture.status, code: code, path: lifecycle), count: 4))

        for round in 1...3 {
            await rig.store.flush(.force)
            let remaining = await rig.store.queueCount
            XCTAssertEqual(remaining, 1, "round \(round): the lifecycle event stays")
        }
        XCTAssertEqual(rig.transport.calls(to: track).count, 1, "the other event went in the first pass")

        await rig.store.flush(.force)                   // fourth try
        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 4)
        let dropped = await rig.store.droppedCount
        XCTAssertEqual(dropped, 1)
    }


    func testQS5_lifecycleEventsCarryAUniqueEventId() async throws {
        let rig = try makeRig()
        let devices = EspressoNotifyDevices(transport: rig.transport, store: rig.store,
                                            deviceInfo: DeviceInfo(deviceId: "d", appVersion: "1", osVersion: "17", timezone: "UTC", locale: "en"))
        let observer = TokenRefreshObserver(devices: devices, store: rig.store, deviceId: "d")
        let tracker = LifecycleTracker(store: rig.store)
        await rig.store.setLastToken("tok-b")       // an event never goes without a push token

        await observer.recordLifecycle(kind: "subscription", old: "tok-a", new: "tok-b")
        await tracker.recordPermissionLifecycle(old: "undetermined", new: "granted")
        await tracker.recordIdentityLifecycle(old: nil, new: "user-1")
        for _ in 0..<300 {
            if rig.transport.calls(to: lifecycle).count >= 3 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let ids = try rig.transport.calls(to: lifecycle).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.request.body)) as? [String: Any])["event_id"] as? String
        }
        XCTAssertEqual(ids.count, 3)
        XCTAssertEqual(Set(ids.compactMap { $0 }).count, 3, "one id per event")
        let pattern = try NSRegularExpression(pattern: "^[A-Za-z0-9_-]{8,64}$")   // the backend's rule
        for id in ids {
            let value = try XCTUnwrap(id)
            XCTAssertNotNil(pattern.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)), value)
        }
    }

    func testQS5b_aRetryOfTheSameEventKeepsItsId() async throws {
        let rig = try makeRig()
        let event = try JSONSerialization.data(
            withJSONObject: ["kind": "permission", "push_token": "tok", "event_id": "0a1b2c3d-0000-4000-8000-000000000001"],
            options: .sortedKeys)
        await rig.store.enqueue(endpoint: lifecycle, body: event, triggerFlush: false)
        rig.transport.script(lifecycle, [failure(503, path: lifecycle), .success(200)])
        await rig.store.flush(.force)
        await rig.store.flush(.force)

        let bodies = rig.transport.calls(to: lifecycle).compactMap(\.request.body)
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies[0], bodies[1], "a retry sends the same bytes, so the server counts it once")
    }


    /// A transport that takes its time, so flushes overlap.
    private final class SlowTransport: EspressoTransporting, @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [Data] = []
        var sent: [Data] { lock.withLock { bodies } }
        func send(_ request: EspressoRequest, op: String) async throws -> Int {
            lock.withLock { bodies.append(request.body ?? Data()) }
            try await Task.sleep(nanoseconds: 30_000_000)
            return 204
        }
        func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
            URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
        }
    }

    private func slowStore(_ transport: SlowTransport) throws -> EspressoStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_qslow_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return EspressoStore(transport: transport, container: dir)
    }

    func testQS6_overlappingFlushesSendEachEventOnce() async throws {
        let transport = SlowTransport()
        let store = try slowStore(transport)
        let bodies = try (1...3).map { try body("opened", id: $0) }
        for data in bodies { await store.enqueue(endpoint: track, body: data, triggerFlush: false) }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<6 { group.addTask { await store.flush() } }
            group.addTask { await store.flush(.force) }
            group.addTask { await store.replay() }
        }

        XCTAssertEqual(transport.sent.count, 3, "each event is sent once")
        XCTAssertEqual(Set(transport.sent), Set(bodies))
        let remaining = await store.queueCount
        XCTAssertEqual(remaining, 0)
    }

    func testQS6b_anEventQueuedDuringAFlushStillGoesOnceAndNothingTwice() async throws {
        let transport = SlowTransport()
        let store = try slowStore(transport)
        let first = try body("opened", id: 1), second = try body("clicked", id: 2)
        await store.enqueue(endpoint: track, body: first, triggerFlush: false)

        let running = Task { await store.flush() }
        try await Task.sleep(nanoseconds: 10_000_000)          // the first send is in flight
        await store.enqueue(endpoint: track, body: second)     // triggers its own flush, which joins
        await running.value
        // The joined flush may still be finishing its second pass.
        for _ in 0..<200 where transport.sent.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        await store.flush()

        XCTAssertEqual(transport.sent.count, 2)
        XCTAssertEqual(Set(transport.sent), Set([first, second]))
        let remaining = await store.queueCount
        XCTAssertEqual(remaining, 0)
    }


    func testQS7_theRetryTimerSendsWhatFailedWhenItsBackoffEnds() async throws {
        let signal = AsyncSignal()
        let rig = try makeRig(random: 0, retrySleep: { _ in await signal.wait() })
        try await enqueue(rig, "opened", id: 1)
        rig.transport.script(track, [failure(500), .success(204)])

        await rig.store.flush()                         // fails, schedules the timer
        XCTAssertEqual(rig.transport.calls(to: track).count, 1)

        rig.clock.advance(3)                            // the back-off ends
        await signal.fire()                             // and the timer wakes
        for _ in 0..<300 {
            if rig.transport.calls(to: track).count >= 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(rig.transport.calls(to: track).count, 2)
        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 0)
    }
}

private actor AsyncSignal {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var fired = false
    func wait() async {
        if fired { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func fire() {
        fired = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
