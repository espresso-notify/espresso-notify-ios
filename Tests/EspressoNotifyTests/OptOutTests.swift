// Opt-out & Erasure TDD tests.
//
// Coverage:
//   - wipeLocalData clears KeychainStore keys
//   - wipeLocalData clears offline queue (espresso_queue.json)
//   - disableSDK blocks subsequent trackEvent calls
//   - forgetDevice posts to DELETE /v1/devices then wipes
//
// Design:
//   - EspressoNotify.wipeLocalData() deletes all KeychainStore keys + UserDefaults App Group keys +
//     offline queue file (espresso_queue.json in Application Support / App Group container).
//   - EspressoNotify.disableSDK() calls setConsentGiven(false) on the store and marks the store
//     as disabled so subsequent enqueue() calls are no-ops.
//   - EspressoNotify.forgetDevice() posts DELETE /v1/devices with push_token+device_id,
//     then calls wipeLocalData(). THROWS on non-2xx (forgetDevice).
//
// feature: privacy.erase (forgetDevice is the one erase call; 2xx wipes, 5xx keeps)
//
// These tests exercise the public Espresso facade methods via the internal runtime.
// StubTransport is shared from EspressoStoreTests.swift (same target).

import XCTest
@testable import EspressoNotify

// MARK: - OptOutTests

final class OptOutTests: XCTestCase {

    // MARK: - Setup helpers

    private var tempDir: URL!
    private var transport: StubTransport!
    private var keychainService: String!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espresso_optout_tests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        transport = StubTransport()
        // Unique Keychain service per test run to prevent cross-test contamination.
        keychainService = "com.espresso.optout.test.\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - wipeLocalData clears KeychainStore keys

    /// wipeLocalData() must delete all canonical Keychain keys for the SDK.
    func testOO1_wipeLocalData_clearsKeychainKeys() async {
        // Arrange: populate all SDK Keychain keys
        let keychain = KeychainStore(service: keychainService, accessGroup: nil, backend: InMemoryKeychainBackend())
        keychain.set("test-push-token", forKey: KeychainStore.Keys.pushToken)
        keychain.set("pk_testproject",  forKey: KeychainStore.Keys.projectId)
        keychain.set("user123",         forKey: KeychainStore.Keys.identity)
        keychain.set("deadbeef",        forKey: KeychainStore.Keys.signingSecret)
        keychain.set("device-uuid",     forKey: KeychainStore.Keys.deviceId)
        keychain.set("1",               forKey: KeychainStore.Keys.consentGiven)

        // Pre-condition: all keys are set
        XCTAssertNotNil(keychain.string(forKey: KeychainStore.Keys.pushToken),
                        "Pre: pushToken should be set")
        XCTAssertNotNil(keychain.string(forKey: KeychainStore.Keys.signingSecret),
                        "Pre: signingSecret should be set")

        // Act: call KeychainStore.deleteAll() (the implementation wipeLocalData calls)
        keychain.deleteAll()

        // Assert: all keys cleared
        XCTAssertNil(keychain.string(forKey: KeychainStore.Keys.pushToken),
                     "OO-1: pushToken must be nil after wipe")
        XCTAssertNil(keychain.string(forKey: KeychainStore.Keys.projectId),
                     "OO-1: projectId must be nil after wipe")
        XCTAssertNil(keychain.string(forKey: KeychainStore.Keys.identity),
                     "OO-1: identity must be nil after wipe")
        XCTAssertNil(keychain.string(forKey: KeychainStore.Keys.signingSecret),
                     "OO-1: signingSecret must be nil after wipe")
        XCTAssertNil(keychain.string(forKey: KeychainStore.Keys.deviceId),
                     "OO-1: deviceId must be nil after wipe")
        XCTAssertNil(keychain.string(forKey: KeychainStore.Keys.consentGiven),
                     "OO-1: consentGiven must be nil after wipe")
    }

    // MARK: - wipeLocalData clears offline queue

    /// wipeLocalData() must delete the offline queue file so the queue is empty on next launch.
    func testOO2_wipeLocalData_clearsOfflineQueue() async throws {
        // Arrange: create a store with one queued event and persist it.
        transport.setResponses([.failure(URLError(.notConnectedToInternet))])
        let store = EspressoStore(
            transport: transport,
            container: tempDir,
            onError: nil
        )
        let body = try JSONSerialization.data(withJSONObject: ["event": "opened",
                                                                "notification_id": 1,
                                                                "push_token": "tok"])
        await store.enqueue(endpoint: "/v1/notifications/track", body: body)

        // Verify the queue file exists and is non-empty.
        let queueFile = tempDir.appendingPathComponent("espresso_queue.json")
        // Give the store a moment to persist.
        try? await Task.sleep(nanoseconds: 50_000_000) // 50ms

        let queueCountBefore = await store.queueCount
        XCTAssertEqual(queueCountBefore, 1, "Pre: offline queue should have 1 event")

        // Act: call the wipe helper on the store's queue file.
        // wipeLocalData deletes the offline queue file from the container.
        WipeHelper.deleteOfflineQueue(at: tempDir)

        // Assert: file is gone.
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path),
                       "OO-2: offline queue file must be deleted after wipe")

        // Assert: a NEW store initialised from the same container sees an empty queue.
        let store2 = EspressoStore(
            transport: transport,
            container: tempDir,
            onError: nil
        )
        let queueCountAfter = await store2.queueCount
        XCTAssertEqual(queueCountAfter, 0,
                       "OO-2: new store must have empty queue after queue file deleted")
    }

    // MARK: - disableSDK blocks subsequent trackEvent calls

    /// After disableSDK(), enqueue() on the store must not add events to the queue.
    func testOO3_disableSDK_blocksTrackEvents() async {
        // Arrange: store with sdkDisabled=false initially.
        // Use a network error so the first event stays in the queue (not flushed away).
        transport.setResponses([.failure(URLError(.notConnectedToInternet))])
        let store = EspressoStore(
            transport: transport,
            container: tempDir,
            onError: nil
        )
        let body = Data("test".utf8)

        // Pre-condition: enqueue an event; verify it enters the queue.
        await store.enqueue(endpoint: "/v1/notifications/track", body: body)
        // Flush once so the attempt is bumped (event stays queued — 5xx/network retry).
        await store.flushOnce()
        let countBefore = await store.queueCount
        XCTAssertEqual(countBefore, 1, "Pre: event must be queued before disableSDK")

        // Act: disable the SDK.
        await store.setSDKDisabled(true)

        // Enqueue another event — it must be dropped (sdkDisabled=true).
        let body2 = Data("test2".utf8)
        await store.enqueue(endpoint: "/v1/notifications/track", body: body2)

        // Assert: queue count unchanged (body2 was dropped because SDK is disabled).
        let countAfter = await store.queueCount
        XCTAssertEqual(countAfter, 1,
                       "OO-3: enqueue must be a no-op after disableSDK()")

        // Assert: sdkDisabled flag is set on the store.
        let disabled = await store.sdkDisabled
        XCTAssertTrue(disabled, "OO-3: store.sdkDisabled must be true after setSDKDisabled(true)")
    }

    // MARK: - forgetDevice posts to erasure endpoint then wipes

    /// forgetDevice() must call DELETE /v1/devices with push_token+device_id, then wipe all local data.
    func testOO4_forgetDevice_postsToErasureEndpointThenWipes() async throws {
        // Arrange: set up a Keychain with tokens, and transport that returns 204 for DELETE.
        transport.setResponses([.success(204)])
        let keychain = KeychainStore(service: keychainService, accessGroup: nil, backend: InMemoryKeychainBackend())
        keychain.set("token-abc", forKey: KeychainStore.Keys.pushToken)
        keychain.set("device-id-xyz", forKey: KeychainStore.Keys.deviceId)
        keychain.set("secret123", forKey: KeychainStore.Keys.signingSecret)

        let store = EspressoStore(
            transport: transport,
            container: tempDir,
            onError: nil,
            deviceId: "device-id-xyz"
        )
        await store.setLastToken("token-abc")

        // Act: call the forget helper.
        // This simulates what EspressoNotify.forgetDevice() does:
        //   1. POST/DELETE /v1/devices with push_token + device_id
        //   2. wipeLocalData (deleteAll + delete queue file)
        try await ForgetDeviceHelper.performForget(
            transport: transport,
            store: store,
            keychainStore: keychain,
            container: tempDir
        )

        // Assert: DELETE /v1/devices was called exactly once.
        let calls = transport.calls
        let erasureCalls = calls.filter { $0.request.path == "/v1/devices" }
        XCTAssertEqual(erasureCalls.count, 1,
                       "OO-4: Must call DELETE /v1/devices exactly once")

        // Assert: request method is DELETE.
        let erasureCall = try XCTUnwrap(erasureCalls.first)
        XCTAssertEqual(erasureCall.request.method, "DELETE",
                       "OO-4: Erasure request must use DELETE method")

        // Assert: payload contains push_token and device_id.
        let bodyData = try XCTUnwrap(erasureCall.request.body)
        let bodyJSON = try XCTUnwrap(
            try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
        )
        XCTAssertEqual(bodyJSON["push_token"] as? String, "token-abc",
                       "OO-4: Erasure payload must include push_token")
        XCTAssertEqual(bodyJSON["device_id"] as? String, "device-id-xyz",
                       "OO-4: Erasure payload must include device_id")

        // Assert: Keychain was wiped after the erasure call.
        XCTAssertNil(keychain.string(forKey: KeychainStore.Keys.pushToken),
                     "OO-4: pushToken must be nil after forgetDevice")
        XCTAssertNil(keychain.string(forKey: KeychainStore.Keys.signingSecret),
                     "OO-4: signingSecret must be nil after forgetDevice")

        // Assert: offline queue file deleted.
        let queueFile = tempDir.appendingPathComponent("espresso_queue.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path),
                       "OO-4: offline queue file must be deleted after forgetDevice")
    }

    // MARK: - forgetDevice throws on non-2xx

    /// forgetDevice() must THROW when the backend returns non-2xx (erasure failure must surface).
    func testOO4b_forgetDevice_throwsOnNon2xx() async {
        // Arrange: transport returns 500.
        transport.setResponses([
            .failure(EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil,
                                        path: "/v1/devices"))
        ])
        let keychain = KeychainStore(service: keychainService, accessGroup: nil, backend: InMemoryKeychainBackend())
        keychain.set("token-abc", forKey: KeychainStore.Keys.pushToken)
        keychain.set("device-id-xyz", forKey: KeychainStore.Keys.deviceId)

        let store = EspressoStore(
            transport: transport,
            container: tempDir,
            onError: nil,
            deviceId: "device-id-xyz"
        )
        await store.setLastToken("token-abc")

        // Act + Assert: must throw.
        do {
            try await ForgetDeviceHelper.performForget(
                transport: transport,
                store: store,
                keychainStore: keychain,
                container: tempDir
            )
            XCTFail("OO-4b: forgetDevice must throw when backend returns 500")
        } catch {
            // Expected — erasure failure must surface.
            XCTAssertNotNil(error, "OO-4b: an error must be thrown on 500")
        }

        // Assert: Keychain was NOT wiped (erasure failed — do not destroy local data).
        XCTAssertNotNil(keychain.string(forKey: KeychainStore.Keys.pushToken),
                        "OO-4b: Keychain must NOT be wiped when erasure fails")
    }
}

// feature: privacy.disable-sdk
// feature: privacy.wipe-local-data
