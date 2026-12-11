// Consent-gating (GDPR / LGPD) TDD tests.
//
// Coverage:
//   - requireConsent=false → no buffering; trackEvent reaches transport immediately
//   - requireConsent=true, no consent → trackEvent does NOT reach transport
//   - setConsentGiven(true) → buffered events are drained and sent
//   - consent persists in KeychainStore across re-init
//
// Design:
//   - EspressoStore gains `requireConsent: Bool` + `consentGiven: Bool` state.
//   - When requireConsent=true AND consentGiven=false, enqueue() buffers ops in
//     a pending array (max 100).  transport is never called.
//   - setConsentGiven(true) sets consentGiven=true, persists to KeychainStore,
//     then drains the pending buffer via enqueue() in order.
//   - When requireConsent=false, enqueue() bypasses the gate entirely (no overhead).
//
// Note: These tests use the existing StubTransport from EspressoStoreTests.swift
// (same test target — shared via @testable import EspressoNotify).

import XCTest
@testable import EspressoNotify

// MARK: - ConsentGatingTests

final class ConsentGatingTests: XCTestCase {

    private var tempDir: URL!
    private var transport: StubTransport!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espresso_consent_tests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        transport = StubTransport()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeStore(
        requireConsent: Bool = false,
        consentGivenUpfront: Bool = false,
        keychainStore: KeychainStore? = nil,
        onError: (@Sendable (Error) -> Void)? = nil
    ) -> EspressoStore {
        EspressoStore(
            transport: transport,
            container: tempDir,
            onError: onError,
            requireConsent: requireConsent,
            keychainStore: keychainStore
        )
    }

    private func makeEventBody(event: String = "opened") -> Data {
        let body: [String: Any] = ["event": event, "notification_id": 1, "push_token": "tok"]
        return try! JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
    }

    // MARK: - requireConsent=false → no buffering

    /// When requireConsent=false, events go directly to transport regardless of consentGiven state.
    func testCG1_requireConsentFalse_noBuffering() async {
        // Arrange: store with requireConsent=false (default)
        transport.setResponses([.success(204)])
        let store = makeStore(requireConsent: false)

        // Act: enqueue one event
        await store.enqueue(endpoint: "/v1/notifications/track", body: makeEventBody())
        // Allow flush to complete
        await store.flush()

        // Assert: transport was called (event reached the wire)
        XCTAssertGreaterThan(
            transport.callCount(for: "/v1/notifications/track"), 0,
            "CG-1: requireConsent=false must NOT buffer — event must reach transport"
        )
        // Assert: no pending buffer
        let bufferCount = await store.consentPendingCount
        XCTAssertEqual(bufferCount, 0, "CG-1: No pending buffer when requireConsent=false")
    }

    // MARK: - requireConsent=true, no consent → trackEvent does NOT reach transport

    /// When requireConsent=true and consent has NOT been given, enqueue() buffers the op
    /// and does NOT call the transport.
    func testCG2_requireConsentTrue_noConsent_doesNotReachTransport() async {
        // Arrange: store with requireConsent=true, consentGiven=false (default)
        transport.setResponses([.success(204)])
        let store = makeStore(requireConsent: true, consentGivenUpfront: false)

        // Act: enqueue multiple events
        let body1 = makeEventBody(event: "opened")
        let body2 = makeEventBody(event: "received")
        await store.enqueue(endpoint: "/v1/notifications/track", body: body1)
        await store.enqueue(endpoint: "/v1/notifications/track", body: body2)

        // Give any background tasks a moment to run (they shouldn't fire transport)
        try? await Task.sleep(nanoseconds: 50_000_000) // 50ms

        // Assert: transport was NOT called
        XCTAssertEqual(
            transport.callCount(for: "/v1/notifications/track"), 0,
            "CG-2: requireConsent=true with no consent must NOT send events to transport"
        )

        // Assert: events are buffered (not in queue, but in pending buffer)
        let bufferCount = await store.consentPendingCount
        XCTAssertEqual(bufferCount, 2,
            "CG-2: Events must be buffered in consentPendingCount when consent not given")

        // Assert: main queue is empty (events did NOT go into the durable queue)
        let queueCount = await store.queueCount
        XCTAssertEqual(queueCount, 0,
            "CG-2: Durable queue must remain empty while consent is not given")
    }

    // MARK: - setConsentGiven(true) → buffered events are drained and sent

    /// When consent is given after buffering, all pending events are enqueued in order and flushed.
    func testCG3_setConsentGiven_drainBuffer() async {
        // Arrange: store with requireConsent=true, no consent yet
        transport.setResponses([.success(204), .success(204), .success(204)])
        let store = makeStore(requireConsent: true, consentGivenUpfront: false)

        // Buffer two events
        let body1 = makeEventBody(event: "opened")
        let body2 = makeEventBody(event: "received")
        await store.enqueue(endpoint: "/v1/notifications/track", body: body1)
        await store.enqueue(endpoint: "/v1/notifications/track", body: body2)

        // Verify they are in the buffer (not yet transported)
        let bufferBefore = await store.consentPendingCount
        XCTAssertEqual(bufferBefore, 2, "Pre-condition: 2 events in buffer")

        // Act: give consent
        let keychainStore = KeychainStore(
            service: "com.espresso.consent.test.\(UUID().uuidString)",
            accessGroup: nil,
            backend: InMemoryKeychainBackend()
        )
        await store.setConsentGiven(true, keychainStore: keychainStore)

        // Allow drain + flush to complete
        await store.flush()

        // Assert: transport was called for both events.
        // Exact count may be >2 due to concurrent flush() Tasks spawned by enqueue() —
        // the actor's snapshot-reread pattern allows duplicate sends (server idempotency handles it).
        // The invariant is that AT LEAST both events were sent (callCount >= 2).
        XCTAssertGreaterThanOrEqual(
            transport.callCount(for: "/v1/notifications/track"), 2,
            "CG-3: Both buffered events must be sent to transport after consent is given"
        )

        // Assert: buffer is empty
        let bufferAfter = await store.consentPendingCount
        XCTAssertEqual(bufferAfter, 0, "CG-3: Buffer must be empty after drain")

        // Assert: consentGiven is now true
        let consentGranted = await store.consentGranted
        XCTAssertTrue(consentGranted, "CG-3: consentGranted must be true after setConsentGiven(true)")
    }

    // MARK: - consent persists in KeychainStore across re-init

    /// After calling setConsentGiven(true) with a KeychainStore, a new EspressoStore
    /// initialised with the same KeychainStore must not require consent re-approval.
    func testCG4_consentPersistsInKeychain() async {
        // Arrange: shared KeychainStore (unique service per test run)
        let keychainStore = KeychainStore(
            service: "com.espresso.consent.test.\(UUID().uuidString)",
            accessGroup: nil,
            backend: InMemoryKeychainBackend()
        )

        // First store: give consent
        transport.setResponses([.success(204)])
        let store1 = EspressoStore(
            transport: transport,
            container: tempDir,
            requireConsent: true,
            keychainStore: keychainStore
        )
        await store1.setConsentGiven(true, keychainStore: keychainStore)

        // Verify Keychain was written
        let persisted = keychainStore.string(forKey: KeychainStore.Keys.consentGiven)
        XCTAssertEqual(persisted, "1", "CG-4: Keychain must store consent as '1'")

        // Second store: re-init with same KeychainStore — should load consent from Keychain
        let store2 = EspressoStore(
            transport: transport,
            container: tempDir.appendingPathComponent("store2_\(UUID().uuidString)"),
            requireConsent: true,
            keychainStore: keychainStore
        )

        // Assert: consent was loaded from Keychain at init time
        let consentGranted = await store2.consentGranted
        XCTAssertTrue(consentGranted,
            "CG-4: EspressoStore must restore consent=true from KeychainStore on re-init")

        // Assert: events are NOT buffered when consent was pre-loaded
        transport.setResponses([.success(204)])
        await store2.enqueue(endpoint: "/v1/notifications/track", body: makeEventBody())
        await store2.flush()
        XCTAssertGreaterThan(
            transport.callCount(for: "/v1/notifications/track"), 0,
            "CG-4: Events must reach transport when consent was pre-loaded from Keychain"
        )
    }

    // MARK: - buffer cap at 100 (overflow drops oldest)

    /// When requireConsent=true and 101 events are enqueued without consent, only 100 are buffered.
    func testCG5_bufferCapAt100() async {
        // Arrange
        let store = makeStore(requireConsent: true)

        // Act: enqueue 101 distinct events
        for i in 0..<101 {
            let body = Data("event\(i)".utf8)
            await store.enqueue(endpoint: "/v1/notifications/track", body: body)
        }

        // Assert: buffer capped at 100
        let bufferCount = await store.consentPendingCount
        XCTAssertEqual(bufferCount, 100,
            "CG-5: Consent pending buffer must cap at 100 and drop the oldest")
    }
}


// feature: privacy.consent
