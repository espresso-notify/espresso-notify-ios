// The silent-push listener API and its short in-memory queue, on a fake clock.
//
// feature: delivery.silent-push
//
//  - Two listeners are called once each with the notification id and the data.
//  - A closed subscription is never called again.
//  - Three events before any listener reach the first listener in arrival order.
//  - The 11th event drops the oldest.
//  - An event older than 60 s is never delivered, one just under it is.
//  - The same notification id twice is delivered once, with and without a listener.
//  - A second listener registered later gets nothing from the queue.
//  - The cap and the window are the shared constants.
//  - The id is forgotten after the window, and still remembered exactly at it.
//  - Through handleRemoteNotification: a silent push reaches the listener, the Bool answer is
//    kept, no `received` is enqueued; a visible push with content-available is not delivered.

import XCTest
@testable import EspressoNotify

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ item: T) { lock.withLock { items.append(item) } }
    var all: [T] { lock.withLock { items } }
}

final class SilentPushDispatcherTests: XCTestCase {

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval = 1_000_000
        var now: TimeInterval { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    private let clock = Clock()
    private var dispatcher: SilentPushDispatcher!

    override func setUp() {
        super.setUp()
        let clock = self.clock
        dispatcher = SilentPushDispatcher(now: { clock.now })
        EspressoNotify.runtime = nil
        SilentPushDispatcher.shared.clear()
    }

    override func tearDown() {
        SilentPushDispatcher.shared.clear()
        EspressoNotify.runtime = nil
        super.tearDown()
    }

    private func event(_ id: UInt, _ data: [String: String] = [:]) -> EspressoSilentPushEvent {
        EspressoSilentPushEvent(notificationId: id, data: data)
    }

    func testSP1TwoListenersAreCalledOnceEachWithTheIdAndTheData() {
        let a = Box<EspressoSilentPushEvent>(), b = Box<EspressoSilentPushEvent>()
        _ = dispatcher.add { a.add($0) }
        _ = dispatcher.add { b.add($0) }
        dispatcher.dispatch(event(42, ["k": "v"]))
        XCTAssertEqual(a.all, [event(42, ["k": "v"])])
        XCTAssertEqual(b.all, [event(42, ["k": "v"])])
    }

    func testSP2ACancelledSubscriptionIsNeverCalledAgain() {
        let seen = Box<UInt>()
        let subscription = dispatcher.add { seen.add($0.notificationId) }
        dispatcher.dispatch(event(1))
        subscription.cancel()
        subscription.cancel()
        dispatcher.dispatch(event(2))
        XCTAssertEqual(seen.all, [1])
    }

    func testSP3EventsBeforeAnyListenerReachTheFirstOneInArrivalOrder() {
        dispatcher.dispatch(event(1)); dispatcher.dispatch(event(2)); dispatcher.dispatch(event(3))
        let seen = Box<UInt>()
        _ = dispatcher.add { seen.add($0.notificationId) }
        XCTAssertEqual(seen.all, [1, 2, 3])
    }

    func testSP4TheEleventhEventDropsTheOldest() {
        for id in 1...11 { dispatcher.dispatch(event(UInt(id))) }
        let seen = Box<UInt>()
        _ = dispatcher.add { seen.add($0.notificationId) }
        XCTAssertEqual(seen.all, Array(2...11))
    }

    func testSP5AnEventOlderThanTheWindowIsNeverDeliveredOneJustUnderItIs() {
        dispatcher.dispatch(event(1))
        clock.advance(30)
        dispatcher.dispatch(event(2))
        clock.advance(29.9)   // event 1 is 59.9 s old, event 2 is 29.9 s old
        let early = Box<UInt>()
        let first = dispatcher.add { early.add($0.notificationId) }
        XCTAssertEqual(early.all, [1, 2])
        first.cancel()

        dispatcher.dispatch(event(3))
        clock.advance(60.001)
        let late = Box<UInt>()
        _ = dispatcher.add { late.add($0.notificationId) }
        XCTAssertEqual(late.all, [], "an event that waited more than 60 s is gone")
    }

    func testSP5bAnEventExactlyAtTheWindowIsKeptAndOneMillisecondOlderIsDropped() {
        dispatcher.dispatch(event(1))
        clock.advance(SilentPushDispatcher.queueTTL)
        let atEdge = Box<UInt>()
        let first = dispatcher.add { atEdge.add($0.notificationId) }
        XCTAssertEqual(atEdge.all, [1], "an event that waited exactly 60 s is still delivered")
        first.cancel()

        dispatcher.dispatch(event(2))
        clock.advance(SilentPushDispatcher.queueTTL + 0.001)
        let past = Box<UInt>()
        _ = dispatcher.add { past.add($0.notificationId) }
        XCTAssertEqual(past.all, [], "an event older than 60 s is dropped")
    }

    func testSP6TheSameIdTwiceIsDeliveredOnce() {
        dispatcher.dispatch(event(7)); dispatcher.dispatch(event(7))
        let queued = Box<UInt>()
        let first = dispatcher.add { queued.add($0.notificationId) }
        XCTAssertEqual(queued.all, [7])

        let live = Box<UInt>()
        _ = dispatcher.add { live.add($0.notificationId) }
        dispatcher.dispatch(event(7)); dispatcher.dispatch(event(8)); dispatcher.dispatch(event(8))
        XCTAssertEqual(live.all, [8])
        first.cancel()
    }

    func testSP7ASecondListenerRegisteredLaterGetsNothingFromTheQueue() {
        dispatcher.dispatch(event(1))
        let a = Box<UInt>(), b = Box<UInt>()
        _ = dispatcher.add { a.add($0.notificationId) }
        _ = dispatcher.add { b.add($0.notificationId) }
        XCTAssertEqual(a.all, [1])
        XCTAssertEqual(b.all, [])
    }

    func testSP8TheCapAndTheWindowAreTheSharedConstants() throws {
        XCTAssertEqual(SilentPushDispatcher.queueMax, try ParityConstants.int("silent_push.queue_max"))
        XCTAssertEqual(Int(SilentPushDispatcher.queueTTL * 1000), try ParityConstants.int("silent_push.queue_ttl_ms"))
    }

    func testSP9TheIdIsForgottenAfterTheWindow() {
        let seen = Box<UInt>()
        _ = dispatcher.add { seen.add($0.notificationId) }
        dispatcher.dispatch(event(5))
        clock.advance(59)
        dispatcher.dispatch(event(5))
        clock.advance(61)
        dispatcher.dispatch(event(5))
        XCTAssertEqual(seen.all, [5, 5])
    }

    func testSP9bAnIdSeenExactlyAtTheWindowIsStillRememberedSoItIsDeliveredOnce() {
        dispatcher.dispatch(event(5))
        clock.advance(SilentPushDispatcher.queueTTL)
        dispatcher.dispatch(event(5))
        let seen = Box<UInt>()
        _ = dispatcher.add { seen.add($0.notificationId) }
        XCTAssertEqual(seen.all, [5])
    }

    // MARK: - Through handleRemoteNotification

    func testSP10ASilentPushReachesTheListenerAndNoReceivedIsEnqueued() async throws {
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123", requireConsent: true),
                                      keychainBackend: InMemoryKeychainBackend())
        let store = try XCTUnwrap(EspressoNotify.runtime?.store)
        let silent = try ContractFixtures.object("apns_silent.json")

        // The push wakes the app before the listener exists, twice with the same id.
        XCTAssertTrue(EspressoNotify.handleRemoteNotification(userInfo: silent))
        XCTAssertTrue(EspressoNotify.handleRemoteNotification(userInfo: silent))

        let seen = Box<EspressoSilentPushEvent>()
        let subscription = EspressoNotify.onSilentPush { seen.add($0) }
        XCTAssertEqual(seen.all.map(\.notificationId), [8123])

        // A visible push that also sets content-available is not silent; a push that is not ours is left alone.
        XCTAssertTrue(EspressoNotify.handleRemoteNotification(userInfo: [
            "aps": ["alert": "hi", "content-available": 1], "notificationId": "9000"]))
        XCTAssertFalse(EspressoNotify.handleRemoteNotification(userInfo: ["aps": ["content-available": 1]]))
        XCTAssertEqual(seen.all.count, 1)

        XCTAssertTrue(EspressoNotify.handleRemoteNotification(userInfo: ["notificationId": "8124", "screen": "inbox"]))
        XCTAssertEqual(seen.all.last, EspressoSilentPushEvent(notificationId: 8124, data: ["screen": "inbox", "notificationId": "8124"]))
        subscription.cancel()

        try await Task.sleep(nanoseconds: 150_000_000)
        let queued = await store.queueCount
        let held = await store.consentPendingCount
        XCTAssertEqual(queued, 0, "a silent push is never reported as received")
        XCTAssertEqual(held, 0)
    }
}
