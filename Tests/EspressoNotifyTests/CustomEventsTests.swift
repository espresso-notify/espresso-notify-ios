// Custom events: trackEvent(name), trackConversion(notificationId), flush()
// and queueStats(), with the validation of the React Native SDK.
//
//   - a custom event: the contract body, its own event_id, no notification id
//   - the name rules (1-64 of letters, digits, _ . : -, starting alphanumeric, not a delivery name)
//   - a conversion: the contract body, no amount, digits only, at least 1
//   - an event waits for the push token; consent and disableSDK() hold it back
//   - flush() sends what the queue holds through a back-off or a Retry-After; queueStats() counts
//   - received and dismissed from the app are spread; opened and clicked are not
//
// The running SDK is started against `WireStub`, so what is asserted is what the app would send.
// Bodies are read against the generated fixture track_request.json.

import XCTest
@testable import EspressoNotify

final class CustomEventsTests: XCTestCase {

    private let track = "/v1/notifications/track"
    private let token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"

    private final class Errors: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Error] = []
        func add(_ e: Error) { lock.withLock { items.append(e) } }
        var all: [Error] { lock.withLock { items } }
    }

    override func setUp() {
        super.setUp()
        WireStub.reset()
        EspressoNotify.runtime = nil
    }

    override func tearDown() {
        EspressoNotify.runtime = nil
        WireStub.reset()
        super.tearDown()
    }

    @discardableResult
    private func start(requireConsent: Bool = false, withToken: Bool = true) async throws -> Errors {
        let errors = Errors()
        try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_abc123", requireConsent: requireConsent, onError: { errors.add($0) }),
            keychainBackend: InMemoryKeychainBackend(), sessionConfiguration: WireStub.sessionConfiguration)
        if withToken { await store().setLastToken(token) }
        return errors
    }

    private func store() -> EspressoStore { EspressoNotify.runtime!.store }

    private func waitForHits(_ count: Int, path: String? = nil) async throws {
        for _ in 0..<300 {
            if (path.map { WireStub.hits(to: $0).count } ?? WireStub.allHits.count) >= count { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 60_000_000)     // give a wrongful extra request time to show
    }

    private var trackKeys: Set<String> { (try? Set(ContractFixtures.object("track_request.json").keys)) ?? [] }


    func testCE1_aCustomEventIsTheContractBodyWithItsOwnEventId() async throws {
        try await start()
        EspressoNotify.trackEvent("order.completed")
        try await waitForHits(1, path: track)

        let hits = WireStub.hits(to: track)
        XCTAssertEqual(hits.count, 1)
        let body = try XCTUnwrap(hits.first?.json)
        XCTAssertEqual(body["event"] as? String, "order.completed")
        XCTAssertEqual(body["push_token"] as? String, token)
        XCTAssertNil(body["notification_id"], "a custom event is never counted on a notification")
        let id = try XCTUnwrap(body["event_id"] as? String)
        XCTAssertNotNil(id.range(of: "^[A-Za-z0-9_-]{8,64}$", options: .regularExpression))
        XCTAssertTrue(Set(body.keys).isSubset(of: trackKeys), "unknown keys: \(Set(body.keys).subtracting(trackKeys))")
        XCTAssertEqual(hits.first?.method, "POST")
    }

    func testCE1b_twoIdenticalEventsAreTwoEventsWithTwoIds() async throws {
        try await start()
        EspressoNotify.trackEvent("signed_up")
        EspressoNotify.trackEvent("signed_up")
        try await waitForHits(2, path: track)

        let ids = WireStub.hits(to: track).compactMap { $0.json?["event_id"] as? String }
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 2)
    }


    func testCE2_validNamesAreSent() async throws {
        try await start()
        let names = ["a", "Z9", "order.completed", "a:b-c_d", "x" + String(repeating: "y", count: 63)]
        for name in names { EspressoNotify.trackEvent(name) }
        try await waitForHits(names.count, path: track)

        let sent = Set(WireStub.hits(to: track).compactMap { $0.json?["event"] as? String })
        XCTAssertEqual(sent, Set(names))
    }

    func testCE2b_invalidNamesSendNothingAndReachOnError() async throws {
        let errors = try await start()
        let names = ["", " ", "a b", "_start", ".start", "-start", "with/slash", "ação", "é",
                     String(repeating: "a", count: 65),
                     "opened", "clicked", "received", "dismissed", "converted", "app_opened"]
        for name in names { EspressoNotify.trackEvent(name) }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(WireStub.hits(to: track).count, 0)
        let invalid = errors.all.filter { if case EspressoNotifyError.invalidArgument = $0 { return true } else { return false } }
        XCTAssertEqual(invalid.count, names.count, "each refusal is reported")
        let waiting = await store().awaitingTokenCount
        XCTAssertEqual(waiting, 0)
    }

    func testCE2c_theNameRuleItself() {
        XCTAssertTrue(EventValidation.isValidCustomEventName(String(repeating: "a", count: 64)))
        XCTAssertFalse(EventValidation.isValidCustomEventName(String(repeating: "a", count: 65)))
        XCTAssertFalse(EventValidation.isValidCustomEventName("opened"))
        XCTAssertTrue(EventValidation.isValidCustomEventName("opened2"))
        XCTAssertTrue(EventValidation.isValidCustomEventName("Opened"), "the reserved names are lower case")
    }


    func testCE3_aConversionIsTheContractBodyWithNoAmount() async throws {
        try await start()
        EspressoNotify.trackConversion("8123")
        try await waitForHits(1, path: track)

        let body = try XCTUnwrap(WireStub.hits(to: track).first?.json)
        XCTAssertEqual(body["event"] as? String, "converted")
        XCTAssertEqual(body["notification_id"] as? Int, 8123, "the string id is sent as the number the server reads")
        XCTAssertEqual(body["push_token"] as? String, token)
        XCTAssertNil(body["value"], "a conversion carries no amount")
        XCTAssertTrue(Set(body.keys).isSubset(of: trackKeys))
    }

    func testCE3b_anInvalidNotificationIdSendsNothingAndReachesOnError() async throws {
        let errors = try await start()
        let values = ["", "abc", "0", "-5", "12.5", "1e3", " 12", "12 ", "+7", "９", "99999999999999999999"]
        for value in values { EspressoNotify.trackConversion(value) }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(WireStub.hits(to: track).count, 0)
        XCTAssertEqual(errors.all.count, values.count)
        XCTAssertNil(EventValidation.conversionNotificationId("9007199254740992"), "past the safe integers")
        XCTAssertEqual(EventValidation.conversionNotificationId("9007199254740991"), 9_007_199_254_740_991)
        XCTAssertEqual(EventValidation.conversionNotificationId("1"), 1)
    }


    func testCE4_anEventWaitsForThePushTokenAndNeverGoesWithAnEmptyOne() async throws {
        try await start(withToken: false)
        EspressoNotify.trackEvent("signed_up")
        EspressoNotify.trackConversion("77")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(WireStub.allHits.count, 0)
        let waiting = await store().awaitingTokenCount
        XCTAssertEqual(waiting, 2)

        await store().setLastToken(token)                 // the register worked
        try await waitForHits(2, path: track)

        let bodies = WireStub.hits(to: track).compactMap(\.json)
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies.compactMap { $0["push_token"] as? String }, [token, token])
        let after = await store().awaitingTokenCount
        XCTAssertEqual(after, 0)
    }

    func testCE4b_withoutConsentNothingIsSent() async throws {
        try await start(requireConsent: true)
        EspressoNotify.trackEvent("signed_up")
        EspressoNotify.trackConversion("77")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(WireStub.allHits.count, 0)

        await EspressoNotify.setConsentGiven(true)       // the buffered operations go
        try await waitForHits(2, path: track)
        XCTAssertEqual(WireStub.hits(to: track).count, 2)
    }

    func testCE4c_aDisabledSdkSendsNothingUntilItIsEnabled() async throws {
        try await start()
        await EspressoNotify.disableSDK()
        EspressoNotify.trackEvent("signed_up")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(WireStub.allHits.count, 0)

        await EspressoNotify.enableSDK()
        EspressoNotify.trackEvent("signed_up")
        try await waitForHits(1, path: track)
        XCTAssertEqual(WireStub.hits(to: track).count, 1)
    }

    func testCE4d_beforeInitializeNothingHappens() {
        EspressoNotify.trackEvent("signed_up")
        EspressoNotify.trackConversion("77")
        XCTAssertEqual(WireStub.allHits.count, 0)
    }


    func testCE5_flushSendsWhatTheQueueHoldsThroughABackoff() async throws {
        try await start()
        WireStub.script(track, [.offline, .offline])
        EspressoNotify.trackEvent("one")
        EspressoNotify.trackEvent("two")
        try await waitForHits(1, path: track)
        for _ in 0..<100 { if await EspressoNotify.queueStats().pending == 2 { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        let before = await EspressoNotify.queueStats()
        XCTAssertEqual(before, EspressoNotify.QueueStats(pending: 2, dropped: 0), "kept for the back-off")

        WireStub.reset()                                  // the network is back
        await EspressoNotify.flush()                      // the back-off does not hold it

        let after = await EspressoNotify.queueStats()
        XCTAssertEqual(after, EspressoNotify.QueueStats(pending: 0, dropped: 0))
        XCTAssertEqual(WireStub.hits(to: track).count, 2)
    }

    func testCE5b_flushGoesThroughARetryAfterAndStatsCountWhatWasRefused() async throws {
        try await start()
        WireStub.script(track, [.status(429, headers: ["Retry-After": "3600"])])
        EspressoNotify.trackEvent("held")
        try await waitForHits(1, path: track)
        for _ in 0..<100 { if await EspressoNotify.queueStats().pending == 1 { break }; try await Task.sleep(nanoseconds: 10_000_000) }

        await EspressoNotify.flush()
        let sent = WireStub.hits(to: track).count
        XCTAssertEqual(sent, 2, "flush() goes through the hour the server asked for")
        let stats = await EspressoNotify.queueStats()
        XCTAssertEqual(stats.pending, 0)

        WireStub.script(track, [.status(422, body: Data(#"{"error":"bad"}"#.utf8))])
        EspressoNotify.trackEvent("refused")
        try await waitForHits(3, path: track)
        for _ in 0..<100 { if await EspressoNotify.queueStats().dropped == 1 { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        let after = await EspressoNotify.queueStats()
        XCTAssertEqual(after, EspressoNotify.QueueStats(pending: 0, dropped: 1), "refused for good: dropped and counted")
    }

    func testCE5c_flushDoesNothingWhileDisabledOrWaitingForConsent() async throws {
        try await start(requireConsent: true)
        await EspressoNotify.flush()
        XCTAssertEqual(WireStub.allHits.count, 0)
        await EspressoNotify.disableSDK()
        await EspressoNotify.flush()
        XCTAssertEqual(WireStub.allHits.count, 0)
    }

    func testCE5d_statsBeforeInitializeAreZero() async {
        let stats = await EspressoNotify.queueStats()
        XCTAssertEqual(stats, EspressoNotify.QueueStats(pending: 0, dropped: 0))
        await EspressoNotify.flush()                      // does not crash
    }


    func testCE6_receivedAndDismissedAreSpreadAndOpenedAndClickedAreNot() async throws {
        let transport = ScriptedTransport()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_spread_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = EspressoStore(transport: transport, container: dir, random: { 0.5 },
                                  batchesTrackEvents: true, spreadWindow: 600)
        await store.setLastToken(token)
        let tracker = EventTracker(store: store)

        tracker.trackReceived(1)
        tracker.trackDismissed(2)
        tracker.trackOpen(3)
        tracker.trackClick(4, action: "buy")
        for _ in 0..<300 {
            if await store.queueCount + transport.calls.count >= 4 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 100_000_000)

        // opened and clicked went at once (alone or together in a batch); received and dismissed wait (300 s here: a
        // window far longer than the test, so a slow runner cannot reach it; with 30 s the CI took 18.5 s and they left).
        var sentEvents: [String?] = []
        for call in transport.calls {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(call.request.body)) as? [String: Any])
            if let events = body["events"] as? [[String: Any]] { sentEvents += events.map { $0["event"] as? String } }
            else { sentEvents.append(body["event"] as? String) }
        }
        XCTAssertEqual(Set(sentEvents), ["opened", "clicked"])
        let held = await store.queue
        XCTAssertEqual(Set(held.map { event in
            (try? JSONSerialization.jsonObject(with: event.body) as? [String: Any])?["event"] as? String
        }), ["received", "dismissed"])
        XCTAssertTrue(held.allSatisfy { $0.spreadUntil != nil })
    }
}

// feature: tracking.custom-event
