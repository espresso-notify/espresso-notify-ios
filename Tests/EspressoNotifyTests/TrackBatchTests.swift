// Delivery reports travel in batches of up to 20 to
// POST /v1/notifications/track/batch, and `received` and `dismissed` wait a random 0 to 30 s.
//
//   - which queued events can be members of a batch; the batch body is the contract fixture
//   - the per-event answer: recorded, rejected for good, rejected for a reason that can pass
//   - a pass sends the due delivery reports in as few requests as possible, 20 at most, one token each
//   - a lone event, converted, app_opened and custom events go to the single route
//   - the answer of an accepted batch decides each event (the generated fixture)
//   - a batch that fails as a whole: 500 keeps them, 400 drops them, a bare 404 means no batch route
//   - received and dismissed wait their spread; opened and clicked do not; a forced flush does not wait
//   - the spread is bounded by 30 s, survives a relaunch and wakes the queue when it ends
//
// Bodies and answers are the generated fixtures track_batch_request.json, track_batch_response.json,
// track_request.json and error_404_unknown_device.json.

import XCTest
@testable import EspressoNotify

private final class FixedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private actor Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var open = false
    func wait() async { if open { return }; await withCheckedContinuation { waiters.append($0) } }
    func release() { open = true; waiters.forEach { $0.resume() }; waiters = [] }
}

final class TrackBatchTests: XCTestCase {

    private let track = "/v1/notifications/track"
    private let batch = "/v1/notifications/track/batch"

    private func fixtureToken() throws -> String { try ContractFixtures.object("track_batch_request.json")["push_token"] as! String }

    private func trackBody(_ event: String, id: Int, token: String, extra: [String: Any] = [:]) throws -> Data {
        var object: [String: Any] = ["event": event, "notification_id": id, "push_token": token]
        object.merge(extra) { $1 }
        return try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    }


    func testTB1_onlyDeliveryReportsOfOneNotificationCanBeMembers() throws {
        let token = try fixtureToken()
        for event in ["opened", "clicked", "received", "dismissed"] {
            let member = TrackBatch.member(endpoint: track, body: try trackBody(event, id: 8123, token: token))
            XCTAssertEqual(member, TrackBatch.Member(notificationId: 8123, event: event, pushToken: token, eventId: nil), event)
        }
        // They travel alone: a conversion, the app_opened sentinel, a custom event, an empty token,
        // another route, a field the batch cannot carry.
        XCTAssertNil(TrackBatch.member(endpoint: track, body: try trackBody("converted", id: 8123, token: token)))
        XCTAssertNil(TrackBatch.member(endpoint: track, body: try trackBody("app_opened", id: 0, token: token)))
        XCTAssertNil(TrackBatch.member(endpoint: track, body: try JSONSerialization.data(
            withJSONObject: ["event": "order.completed", "event_id": "abcdefgh1", "push_token": token])))
        XCTAssertNil(TrackBatch.member(endpoint: track, body: try trackBody("opened", id: 1, token: "")))
        XCTAssertNil(TrackBatch.member(endpoint: "/v1/devices/lifecycle", body: try trackBody("opened", id: 1, token: token)))
        XCTAssertNil(TrackBatch.member(endpoint: track, body: try trackBody("opened", id: 1, token: token, extra: ["value": 5.0])))
        XCTAssertNil(TrackBatch.member(endpoint: track, body: Data("not json".utf8)))
    }

    func testTB1b_theBatchBodyIsTheContractFixture() throws {
        let fixture = try ContractFixtures.object("track_batch_request.json")
        let token = fixture["push_token"] as! String
        let events = (fixture["events"] as! [[String: Any]]).prefix(3)     // the three delivery reports
        let members = try events.map { item -> TrackBatch.Member in
            let body = try trackBody(item["event"] as! String, id: item["notification_id"] as! Int, token: token,
                                     extra: ["event_id": item["event_id"] as! String])
            return try XCTUnwrap(TrackBatch.member(endpoint: track, body: body))
        }

        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(TrackBatch.body(for: members))) as? [String: Any])

        XCTAssertEqual(Set(sent.keys), Set(["events", "push_token"]))
        XCTAssertEqual(sent["push_token"] as? String, token)
        let sentEvents = try XCTUnwrap(sent["events"] as? [[String: Any]])
        XCTAssertEqual(sentEvents.count, 3)
        for (got, want) in zip(sentEvents, events) {
            XCTAssertEqual(got["event"] as? String, want["event"] as? String)
            XCTAssertEqual(got["notification_id"] as? Int, want["notification_id"] as? Int)
            XCTAssertEqual(got["event_id"] as? String, want["event_id"] as? String)
            XCTAssertEqual(Set(got.keys), Set(want.keys), "no key the fixture does not have")
        }
    }


    func testTB2_theAnswerOfAnAcceptedBatchDecidesEachEvent() throws {
        let body = try ContractFixtures.body("track_batch_response.json")
        let response = try JSONDecoder().decode(TrackBatch.Response.self, from: body)
        XCTAssertEqual(TrackBatch.verdicts(count: 5, response: response),
                       [.recorded, .recorded, .recorded, .recorded, .refused(code: "invalid_event")])

        let custom = Data(#"{"results":[{"index":0,"status":"rejected","code":"rate_limited","retry_after":12},{"index":1,"status":"rejected","code":"track_unavailable"},{"index":2,"status":"recorded"},{"index":9,"status":"rejected","code":"x"}]}"#.utf8)
        let decoded = try JSONDecoder().decode(TrackBatch.Response.self, from: custom)
        XCTAssertEqual(TrackBatch.verdicts(count: 3, response: decoded),
                       [.retry(retryAfter: 12), .retry(retryAfter: nil), .recorded], "an index out of range is ignored")
        XCTAssertEqual(TrackBatch.verdicts(count: 2, response: nil), [.recorded, .recorded], "no answer body: all recorded")
    }

    // MARK: - through the store

    private struct Rig {
        let store: EspressoStore
        let transport: ScriptedTransport
        let clock: FixedClock
        let dir: URL
    }

    private func makeRig(batching: Bool = true, spread: TimeInterval = 0, random: Double = 0,
                         retrySleep: @escaping @Sendable (TimeInterval) async -> Void = { _ in
                             try? await Task.sleep(nanoseconds: 60_000_000_000) }) throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_batch_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let transport = ScriptedTransport()
        let clock = FixedClock()
        let store = EspressoStore(transport: transport, container: dir, clock: { clock.now }, random: { random },
                                  retrySleep: retrySleep, batchesTrackEvents: batching, spreadWindow: spread)
        return Rig(store: store, transport: transport, clock: clock, dir: dir)
    }

    private func enqueue(_ rig: Rig, _ event: String, id: Int, token: String, spread: Bool = false) async throws {
        await rig.store.enqueue(endpoint: track, body: try trackBody(event, id: id, token: token),
                                triggerFlush: false, spread: spread)
    }

    private func sentEvents(_ call: ScriptedTransport.Call) throws -> [[String: Any]] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(call.request.body)) as? [String: Any])
        return try XCTUnwrap(body["events"] as? [[String: Any]])
    }


    func testTS1_dueReportsOfOneTokenGoInOneBatch() async throws {
        let rig = try makeRig()
        let token = try fixtureToken()
        try await enqueue(rig, "received", id: 8123, token: token)
        try await enqueue(rig, "clicked", id: 8123, token: token)
        try await enqueue(rig, "dismissed", id: 8123, token: token)

        await rig.store.flush()

        XCTAssertEqual(rig.transport.calls(to: batch).count, 1)
        XCTAssertEqual(rig.transport.calls(to: track).count, 0)
        let call = try rig.transport.call(batch)
        XCTAssertEqual(call.request.method, "POST")
        XCTAssertEqual(try sentEvents(call).map { $0["event"] as? String }, ["received", "clicked", "dismissed"])
        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 0)
    }

    func testTS1b_atMostTwentyEventsPerRequest() async throws {
        let rig = try makeRig()
        let token = try fixtureToken()
        for i in 1...45 { try await enqueue(rig, "received", id: i, token: token) }

        await rig.store.flush()

        XCTAssertEqual(try rig.transport.calls(to: batch).map { try sentEvents($0).count }, [20, 20, 5])
        XCTAssertEqual(rig.transport.calls(to: track).count, 0)
    }

    func testTS1c_aSingleEventLeftOverGoesToTheSingleRoute() async throws {
        let rig = try makeRig()
        let token = try fixtureToken()
        for i in 1...21 { try await enqueue(rig, "received", id: i, token: token) }

        await rig.store.flush()

        XCTAssertEqual(try rig.transport.calls(to: batch).map { try sentEvents($0).count }, [20])
        XCTAssertEqual(rig.transport.calls(to: track).count, 1, "the 21st is alone")
    }

    func testTS1d_aBatchHoldsOneTokenOnly() async throws {
        let rig = try makeRig()
        let token = try fixtureToken()
        try await enqueue(rig, "received", id: 1, token: token)
        try await enqueue(rig, "received", id: 2, token: token)
        try await enqueue(rig, "received", id: 3, token: token + "-other")
        try await enqueue(rig, "received", id: 4, token: token + "-other")

        await rig.store.flush()

        let calls = rig.transport.calls(to: batch)
        XCTAssertEqual(calls.count, 2)
        let tokens = try calls.map { (try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.request.body)) as? [String: Any]))["push_token"] as? String }
        XCTAssertEqual(tokens, [token, token + "-other"])
    }


    func testTS2_conversionsAppOpenedAndCustomEventsAlwaysGoAlone() async throws {
        let rig = try makeRig()
        let token = try fixtureToken()
        try await enqueue(rig, "received", id: 1, token: token)
        try await enqueue(rig, "converted", id: 1, token: token)
        try await enqueue(rig, "app_opened", id: 0, token: token)
        await rig.store.enqueue(endpoint: track, body: try JSONSerialization.data(
            withJSONObject: ["event": "order.completed", "event_id": "abcdefgh1", "push_token": token], options: .sortedKeys),
            triggerFlush: false)
        try await enqueue(rig, "received", id: 2, token: token)
        try await enqueue(rig, "received", id: 3, token: token)

        await rig.store.flush()

        let order = rig.transport.calls.map(\.request.path)
        XCTAssertEqual(order, [track, track, track, track, batch], "the first received is alone (a lone event), the last two batch")
        XCTAssertEqual(try sentEvents(try rig.transport.call(batch)).map { $0["notification_id"] as? Int }, [2, 3])
    }

    func testTS2b_withBatchingOffEveryEventGoesAlone() async throws {
        let rig = try makeRig(batching: false)
        let token = try fixtureToken()
        for i in 1...3 { try await enqueue(rig, "received", id: i, token: token) }
        await rig.store.flush()
        XCTAssertEqual(rig.transport.calls(to: track).count, 3)
        XCTAssertEqual(rig.transport.calls(to: batch).count, 0)
    }


    func testTS3_theGeneratedAnswerDecidesEachEvent() async throws {
        let rig = try makeRig()
        let token = try fixtureToken()
        let fixture = try ContractFixtures.object("track_batch_request.json")
        // The five events of the fixture, as queued bodies.
        for item in fixture["events"] as! [[String: Any]] {
            let name = item["event"] as! String
            var object: [String: Any] = ["event": name, "push_token": token, "notification_id": (item["notification_id"] as? Int) ?? 0]
            if let id = item["event_id"] { object["event_id"] = id }
            // app_opened and the invalid name cannot be batch members; queue the three that can and
            // two more delivery events so the answer has five entries.
            if TrackBatch.batchableEvents.contains(name) {
                await rig.store.enqueue(endpoint: track, body: try JSONSerialization.data(withJSONObject: object, options: .sortedKeys), triggerFlush: false)
            }
        }
        for id in [9001, 9002] { try await enqueue(rig, "received", id: id, token: token) }
        // The answer of the fixture rejects the entry at index 4 with invalid_event.
        rig.transport.answer(batch, with: try ContractFixtures.body("track_batch_response.json"))
        XCTAssertEqual(rig.transport.calls.count, 0)

        await rig.store.flush()

        XCTAssertEqual(try sentEvents(try rig.transport.call(batch)).count, 5)
        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 0, "four recorded, one rejected for good: none stays")
        let dropped = await rig.store.droppedCount
        XCTAssertEqual(dropped, 1, "only the rejected one counts as dropped")
    }

    func testTS3b_aRejectionThatCanPassKeepsTheEventWithItsRetryAfter() async throws {
        let rig = try makeRig()
        let token = try fixtureToken()
        for i in 1...3 { try await enqueue(rig, "received", id: i, token: token) }
        rig.transport.answer(batch, with: Data(#"{"recorded":1,"rejected":2,"results":[{"index":0,"status":"recorded"},{"index":1,"status":"rejected","code":"rate_limited","retry_after":30},{"index":2,"status":"rejected","code":"track_unavailable"}]}"#.utf8))

        await rig.store.flush()

        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 2, "the two rejected for a reason that can pass stay")
        let attempt = await rig.store.firstEventAttempt
        XCTAssertEqual(attempt, 1)
        let dropped = await rig.store.droppedCount
        XCTAssertEqual(dropped, 0)

        await rig.store.flush()                    // held by the Retry-After of 30 s
        XCTAssertEqual(rig.transport.calls(to: batch).count, 1)
        rig.clock.advance(31)
        rig.transport.answer(batch, with: Data(#"{"results":[]}"#.utf8))
        await rig.store.flush()
        let after = await rig.store.queueCount
        XCTAssertEqual(after, 0)
    }


    private func fail(_ status: Int, code: String? = nil) -> Result<Int, Error> {
        httpFailure(status, code: code, path: batch)
    }

    func testTS4_aBatchThatFailsAsAWholeKeepsOrDropsItsEvents() async throws {
        let token = try fixtureToken()
        // 500: all of them stay, each with a try counted.
        let kept = try makeRig()
        for i in 1...3 { try await enqueue(kept, "received", id: i, token: token) }
        kept.transport.script(batch, [fail(500)])
        await kept.store.flush()
        let keptCount = await kept.store.queueCount
        XCTAssertEqual(keptCount, 3)
        let attempt = await kept.store.firstEventAttempt
        XCTAssertEqual(attempt, 1)

        // 400: all of them are dropped.
        let dropped = try makeRig()
        for i in 1...3 { try await enqueue(dropped, "received", id: i, token: token) }
        dropped.transport.script(batch, [fail(400, code: "batch_too_large")])
        await dropped.store.flush()
        let droppedCount = await dropped.store.queueCount
        XCTAssertEqual(droppedCount, 0)
        let counted = await dropped.store.droppedCount
        XCTAssertEqual(counted, 3)

        // 404 with a code from a route that exists (unknown_device): refused for good, no fallback.
        let unknown = try makeRig()
        let fixture = try ContractFixtures.errorAnswer("error_404_unknown_device.json")
        for i in 1...2 { try await enqueue(unknown, "received", id: i, token: token) }
        unknown.transport.script(batch, [fail(fixture.status, code: fixture.bodyObject["code"] as? String)])
        await unknown.store.flush()
        XCTAssertEqual(unknown.transport.calls(to: track).count, 0)
        let unknownCount = await unknown.store.queueCount
        XCTAssertEqual(unknownCount, 0)
    }

    func testTS4b_aBare404MeansNoBatchRouteAndTheEventsGoOneByOne() async throws {
        let rig = try makeRig()
        let token = try fixtureToken()
        for i in 1...3 { try await enqueue(rig, "received", id: i, token: token) }
        rig.transport.script(batch, [fail(404)])

        await rig.store.flush()

        XCTAssertEqual(rig.transport.calls(to: batch).count, 1)
        XCTAssertEqual(rig.transport.calls(to: track).count, 3, "no event is lost")
        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 0)

        // For the rest of the process the batch route is not tried again.
        for i in 4...6 { try await enqueue(rig, "received", id: i, token: token) }
        await rig.store.flush()
        XCTAssertEqual(rig.transport.calls(to: batch).count, 1)
        XCTAssertEqual(rig.transport.calls(to: track).count, 6)
    }


    func testTS5_receivedAndDismissedWaitTheirSpreadAndOpenedAndClickedDoNot() async throws {
        let rig = try makeRig(spread: 30, random: 0.5)             // 15 s
        let token = try fixtureToken()
        try await enqueue(rig, "received", id: 1, token: token, spread: true)
        try await enqueue(rig, "dismissed", id: 1, token: token, spread: true)

        await rig.store.flush()
        await rig.store.flush(.due)
        XCTAssertEqual(rig.transport.calls.count, 0, "held for the spread")

        rig.clock.advance(14.9)
        await rig.store.flush()
        XCTAssertEqual(rig.transport.calls.count, 0, "still held")

        rig.clock.advance(0.2)
        await rig.store.flush()
        XCTAssertEqual(rig.transport.calls(to: batch).count, 1, "both go together once the spread ends")
        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 0)
    }

    func testTS5b_anOpenedGoesAtOnceAndAForcedFlushDoesNotWait() async throws {
        let rig = try makeRig(spread: 30, random: 0.9)
        let token = try fixtureToken()
        try await enqueue(rig, "received", id: 1, token: token, spread: true)
        try await enqueue(rig, "opened", id: 1, token: token)       // no spread

        await rig.store.flush()
        XCTAssertEqual(rig.transport.calls(to: track).count, 1, "only the opened went")
        let held = await rig.store.queueCount
        XCTAssertEqual(held, 1)

        await rig.store.flush(.force)                               // the app's own flush()
        XCTAssertEqual(rig.transport.calls(to: track).count, 2)
        let remaining = await rig.store.queueCount
        XCTAssertEqual(remaining, 0)
    }

    func testTS5c_aStoreWithoutASpreadWindowSendsAtOnce() async throws {
        let rig = try makeRig(spread: 0, random: 0.9)
        try await enqueue(rig, "received", id: 1, token: try fixtureToken(), spread: true)
        await rig.store.flush()
        XCTAssertEqual(rig.transport.calls.count, 1)
    }


    func testTS6_theSpreadIsBoundedByThirtySeconds() async throws {
        for random in [0.0, 0.25, 0.5, 0.999] {
            let rig = try makeRig(spread: 30, random: random)
            try await enqueue(rig, "received", id: 1, token: try fixtureToken(), spread: true)
            let first = await rig.store.queue.first
            let until = try XCTUnwrap(first?.spreadUntil)
            let wait = until.timeIntervalSince(rig.clock.now)
            XCTAssertEqual(wait, random * 30, accuracy: 0.0001)
            XCTAssertLessThan(wait, 30)
            XCTAssertGreaterThanOrEqual(wait, 0)
        }
    }

    func testTS6b_theSpreadSurvivesARelaunch() async throws {
        let rig = try makeRig(spread: 30, random: 0.5)
        try await enqueue(rig, "received", id: 1, token: try fixtureToken(), spread: true)
        let firstQueued = await rig.store.queue.first
        let before = try XCTUnwrap(firstQueued?.spreadUntil)

        let relaunched = EspressoStore(transport: rig.transport, container: rig.dir, clock: { rig.clock.now },
                                       batchesTrackEvents: true)
        let firstReloaded = await relaunched.queue.first
        let after = try XCTUnwrap(firstReloaded?.spreadUntil)
        XCTAssertEqual(after.timeIntervalSince1970, before.timeIntervalSince1970, accuracy: 0.001)
        await relaunched.flush()
        XCTAssertEqual(rig.transport.calls.count, 0, "still held after the relaunch")
    }

    func testTS6d_theRunningSdkBatchesAndSpreads() async throws {
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil }
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend(),
                                      sessionConfiguration: WireStub.sessionConfiguration)
        let store = try XCTUnwrap(EspressoNotify.runtime?.store)
        let batches = await store.batchesTrackEvents
        let window = await store.spreadWindow
        XCTAssertTrue(batches)
        XCTAssertEqual(window, 30)
    }

    func testTS6c_theQueueWakesWhenTheSpreadEnds() async throws {
        let gate = Gate()
        let rig = try makeRig(spread: 30, random: 0.5, retrySleep: { _ in await gate.wait() })
        let token = try fixtureToken()
        try await enqueue(rig, "received", id: 1, token: token, spread: true)
        try await enqueue(rig, "received", id: 2, token: token, spread: true)
        await rig.store.flush()                 // nothing due: arms the timer for the spread end
        XCTAssertEqual(rig.transport.calls.count, 0)

        rig.clock.advance(16)
        await gate.release()                    // the timer wakes

        for _ in 0..<300 where rig.transport.calls(to: batch).isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(rig.transport.calls(to: batch).count, 1)
    }
}

// feature: tracking.batching
