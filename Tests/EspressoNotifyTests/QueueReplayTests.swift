// The persisted queue is replayed when the app starts, comes to the
// foreground and regains the network.
//
// The queue file is written the way a previous run leaves it. Each trigger is tested alone: the
// foreground and network tests use `start()` (which only registers the triggers), the launch test
// uses `launch()` (what the runtime calls at init).

import XCTest
@testable import EspressoNotify

/// A network monitor the test fires by hand.
private final class FakePathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var starts = 0
    private var cancels = 0

    func start(onSatisfied: @escaping @Sendable () -> Void) {
        lock.withLock { handler = onSatisfied; starts += 1 }
    }
    func cancel() { lock.withLock { handler = nil; cancels += 1 } }
    var cancelCount: Int { lock.withLock { cancels } }
    var startCount: Int { lock.withLock { starts } }
    func fire() { lock.withLock { handler }?() }
}

final class QueueReplayTests: XCTestCase {

    private var dir: URL!
    private var transport: StubTransport!
    private let trackBody = Data(#"{"event":"opened","notification_id":8123,"push_token":"tok"}"#.utf8)

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_replay_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        transport = StubTransport()
        transport.setResponses([.success(204)])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    /// What an earlier run left on disk: one event not yet delivered.
    private func persistOneEvent() throws {
        let queue = [QueuedEvent(endpoint: "/v1/notifications/track", body: trackBody)]
        try JSONEncoder().encode(queue).write(to: dir.appendingPathComponent("espresso_queue.json"))
    }

    private func makeStore(_ monitor: FakePathMonitor = FakePathMonitor()) -> EspressoStore {
        EspressoStore(transport: transport, container: dir, pathMonitor: monitor, networkSettleDelay: 0)
    }

    private func waitForCalls(_ expected: Int) async throws {
        for _ in 0..<300 {
            if transport.calls.count >= expected { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func assertDelivered(_ store: EspressoStore, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitForCalls(1)
        XCTAssertEqual(transport.calls.map(\.request.path), ["/v1/notifications/track"], file: file, line: line)
        XCTAssertEqual(transport.calls.first?.request.body, trackBody, file: file, line: line)
        let remaining = await store.queueCount
        XCTAssertEqual(remaining, 0, file: file, line: line)
    }

    func testTheLaunchReplaysThePersistedQueue() async throws {
        try persistOneEvent()
        let store = makeStore()
        let before = await store.queueCount
        XCTAssertEqual(before, 1, "the store loads what the earlier run left")
        XCTAssertEqual(transport.calls.count, 0, "nothing is sent by merely creating the store")

        await store.launch()

        try await assertDelivered(store)
        let started = await store.isStarted
        XCTAssertTrue(started, "launch also registers the foreground and network triggers")
    }

    func testComingToTheForegroundReplaysTheQueue() async throws {
        try persistOneEvent()
        let store = makeStore()
        await store.start()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(transport.calls.count, 0, "start() alone replays nothing")

        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)

        try await assertDelivered(store)
    }

    func testRegainingTheNetworkReplaysTheQueue() async throws {
        try persistOneEvent()
        let monitor = FakePathMonitor()
        let store = makeStore(monitor)
        await store.start()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(transport.calls.count, 0, "start() alone replays nothing")

        monitor.fire()   // the path became usable

        try await assertDelivered(store)
    }

    func testStartingTwiceRegistersTheTriggersOnce() async throws {
        let monitor = FakePathMonitor()
        let store = makeStore(monitor)
        await store.start()
        await store.start()
        await store.launch()
        XCTAssertEqual(monitor.startCount, 1)
    }

    func testTheRuntimeLaunchesTheStoreAtInit() async throws {
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil }
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"),
                                      keychainBackend: InMemoryKeychainBackend())
        let store = try XCTUnwrap(EspressoNotify.runtime?.store)
        var started = false
        for _ in 0..<300 where !started {
            started = await store.isStarted
            if !started { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        XCTAssertTrue(started, "initialize must start the store, which nothing did before")
    }

    // feature: platform.destroy
    func testStopRemovesTheForegroundTriggerAndCancelsTheMonitor() async throws {
        let monitor = FakePathMonitor()
        let store = makeStore(monitor)
        await store.start()
        await store.stop()
        let started = await store.isStarted
        XCTAssertFalse(started, "stop resets started")
        XCTAssertEqual(monitor.cancelCount, 1, "stop cancels the path monitor")

        await store.enqueue(endpoint: "/v1/notifications/track", body: trackBody, triggerFlush: false)
        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)
        monitor.fire()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(transport.calls.count, 0, "after stop nothing is flushed on foreground or network")
    }

    // feature: platform.destroy
    func testStopHandsOffTheQueuedEventsAndStartWorksAgain() async throws {
        try persistOneEvent()
        let monitor = FakePathMonitor()
        let store = makeStore(monitor)
        await store.start()
        await store.stop()
        try await assertDelivered(store)
        await store.stop()   // idempotent
        XCTAssertEqual(monitor.cancelCount, 1)
        await store.start()
        let started = await store.isStarted
        XCTAssertTrue(started)
        XCTAssertEqual(monitor.startCount, 2)
    }

    // feature: platform.destroy
    func testStopOnAStoreThatNeverStartedDoesNothing() async throws {
        let monitor = FakePathMonitor()
        let store = makeStore(monitor)
        await store.stop()
        XCTAssertEqual(monitor.cancelCount, 0)
    }
}
