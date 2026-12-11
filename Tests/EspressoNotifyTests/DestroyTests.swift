// `EspressoNotify.destroy()`: the SDK ends cleanly and can be initialized again.

import XCTest
import UserNotifications
@testable @_spi(Teardown) import EspressoNotify

/// A notification center the test owns; it holds whatever delegate was set last.
private final class FakeCenter: NotificationCenterSeam, @unchecked Sendable {
    private let lock = NSLock()
    private var delegate: AnyObject?
    var currentDelegate: AnyObject? { lock.withLock { delegate } }
    func setDelegate(_ delegate: (any UNUserNotificationCenterDelegate)?) {
        lock.withLock { self.delegate = delegate }
    }
}

private final class HostDelegate: NSObject, UNUserNotificationCenterDelegate {}

final class DestroyTests: XCTestCase {

    override func setUp() async throws {
        await EspressoNotify.destroy()
    }

    override func tearDown() async throws {
        await EspressoNotify.destroy()
    }

    private func start() throws {
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"),
                                      keychainBackend: InMemoryKeychainBackend())
    }

    // feature: platform.destroy
    func testDestroyThenInitializeWorks() async throws {
        try start()
        XCTAssertTrue(EspressoNotify.isInitialized)
        await EspressoNotify.destroy()
        XCTAssertFalse(EspressoNotify.isInitialized)
        try start()
        XCTAssertTrue(EspressoNotify.isInitialized)
    }

    // feature: platform.destroy
    func testSecondDestroyAndDestroyBeforeInitializeAreNoOps() async throws {
        await EspressoNotify.destroy()
        try start()
        await EspressoNotify.destroy()
        await EspressoNotify.destroy()
        XCTAssertFalse(EspressoNotify.isInitialized)
    }

    // feature: platform.destroy
    func testDestroyStopsTheStoreAndGivesBackItsOwnDelegate() async throws {
        try start()
        let runtime = try XCTUnwrap(EspressoNotify.runtime)
        let center = FakeCenter()
        runtime.notificationDelegate.setup(center: center)
        XCTAssertTrue(center.currentDelegate === runtime.notificationDelegate)
        var started = false
        for _ in 0..<300 where !started {
            started = await runtime.store.isStarted
            if !started { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        XCTAssertTrue(started)
        await EspressoNotify.destroy()
        XCTAssertNil(center.currentDelegate, "the SDK's own delegate is given back")
        let stillStarted = await runtime.store.isStarted
        XCTAssertFalse(stillStarted, "the replay triggers are stopped")
    }

    // feature: platform.destroy
    func testDestroyLeavesTheHostDelegateAlone() async throws {
        try start()
        let center = FakeCenter()
        try XCTUnwrap(EspressoNotify.runtime).notificationDelegate.setup(center: center)
        let host = HostDelegate()
        center.setDelegate(host)
        await EspressoNotify.destroy()
        XCTAssertTrue(center.currentDelegate === host, "a delegate the host set after ours stays")
    }

    // feature: platform.destroy
    func testDestroyClearsHandlersAndRunsTheHooksOnce() async throws {
        try start()
        let fired = LockedValue<Int>(0)
        EspressoNotify.registerTeardown { fired.withLock { $0 += 1 } }
        EspressoNotify.swizzleEnabled = true
        await EspressoNotify.destroy()
        XCTAssertEqual(fired.withLock { $0 }, 1)
        XCTAssertFalse(EspressoNotify.swizzleEnabled)
        try start()
        await EspressoNotify.destroy()
        XCTAssertEqual(fired.withLock { $0 }, 1, "a hook runs for one destroy only")
    }

    // feature: platform.destroy
    func testTheOldRuntimeIsDeallocated() async throws {
        try start()
        weak let weakRuntime: EspressoRuntime? = EspressoNotify.runtime
        XCTAssertNotNil(weakRuntime)
        await EspressoNotify.destroy()
        for _ in 0..<100 where weakRuntime != nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNil(weakRuntime, "nothing keeps the runtime alive after destroy")
    }
}
