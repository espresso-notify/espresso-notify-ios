// The public calls `EspressoNotify.trackReceived(_:)` and `EspressoNotify.trackDismissed(_:)`, for an app that handles a
// push on its own (the SDK reports both itself for the push its extension and delegate handle).
//
//   - trackReceived queues `received` with the notification id and the push token, as the contract body
//   - trackDismissed queues `dismissed` with the notification id and the push token, as the contract body
//   - before initialize both calls do nothing
//   - consent and disableSDK() hold both back, and what waited for consent is queued once it is given
//
// Both events wait for their spread (0 to 30 s) in the offline queue, so the tests read the queue and `flush()` sends it.
// The running SDK is started against `WireStub`, so what is asserted is what the app would send.

import XCTest
@testable import EspressoNotify

final class TrackReceivedDismissedTests: XCTestCase {

    private let token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"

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

    private func start(requireConsent: Bool = false) async throws {
        try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_abc123", requireConsent: requireConsent),
            keychainBackend: InMemoryKeychainBackend(), sessionConfiguration: WireStub.sessionConfiguration)
        await store().setLastToken(token)
    }

    private func store() -> EspressoStore { EspressoNotify.runtime!.store }

    /// The queued bodies once at least `count` events wait (or the wait ran out).
    private func queuedBodies(atLeast count: Int) async throws -> [[String: Any]] {
        for _ in 0..<300 {
            if await store().queueCount >= count { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 60_000_000)     // give a wrongful extra event time to show
        return await store().queue.compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
    }

    func testRD1_trackReceivedQueuesReceivedWithTheNotificationId() async throws {
        try await start()
        EspressoNotify.trackReceived(8123)

        let bodies = try await queuedBodies(atLeast: 1)

        XCTAssertEqual(bodies.count, 1)
        XCTAssertEqual(bodies.first?["event"] as? String, "received")
        XCTAssertEqual(bodies.first?["notification_id"] as? Int, 8123)
        XCTAssertEqual(bodies.first?["push_token"] as? String, token)
    }

    func testRD2_trackDismissedQueuesDismissedWithTheNotificationId() async throws {
        try await start()
        EspressoNotify.trackDismissed(8123)

        let bodies = try await queuedBodies(atLeast: 1)

        XCTAssertEqual(bodies.count, 1)
        XCTAssertEqual(bodies.first?["event"] as? String, "dismissed")
        XCTAssertEqual(bodies.first?["notification_id"] as? Int, 8123)
        XCTAssertEqual(bodies.first?["push_token"] as? String, token)
    }

    func testRD2b_flushSendsBothToTheServer() async throws {
        try await start()
        EspressoNotify.trackReceived(7)
        EspressoNotify.trackDismissed(7)
        _ = try await queuedBodies(atLeast: 2)

        await EspressoNotify.flush()

        let sent = WireStub.allHits.flatMap { hit -> [String] in
            guard let json = hit.json else { return [] }
            if let events = json["events"] as? [[String: Any]] { return events.compactMap { $0["event"] as? String } }
            return [json["event"] as? String].compactMap { $0 }
        }
        XCTAssertEqual(Set(sent), ["received", "dismissed"])
    }

    func testRD3_beforeInitializeNothingHappens() {
        EspressoNotify.trackReceived(1)
        EspressoNotify.trackDismissed(1)
        XCTAssertEqual(WireStub.allHits.count, 0)
    }

    func testRD4_withoutConsentNothingIsQueuedAndConsentReleasesIt() async throws {
        try await start(requireConsent: true)
        EspressoNotify.trackReceived(5)
        EspressoNotify.trackDismissed(5)
        try await Task.sleep(nanoseconds: 200_000_000)
        let waiting = await store().queueCount
        XCTAssertEqual(waiting, 0)
        XCTAssertEqual(WireStub.allHits.count, 0)

        await EspressoNotify.setConsentGiven(true)

        let bodies = try await queuedBodies(atLeast: 2)
        XCTAssertEqual(Set(bodies.compactMap { $0["event"] as? String }), ["received", "dismissed"])
    }

    func testRD4b_aDisabledSdkQueuesNothing() async throws {
        try await start()
        await EspressoNotify.disableSDK()
        EspressoNotify.trackReceived(6)
        EspressoNotify.trackDismissed(6)
        try await Task.sleep(nanoseconds: 200_000_000)

        let queued = await store().queueCount
        XCTAssertEqual(queued, 0)
        XCTAssertEqual(WireStub.allHits.count, 0)
    }
}

// feature: tracking.received
// feature: tracking.dismissed
