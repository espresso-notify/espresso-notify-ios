// What the Notification Service Extension could not send
// reaches the app's queue exactly once, and the extension signs its request with the shared key.
//
// The extension runs in its own process and cannot be started by `swift test`; its queue file and
// its request builder live in the core module so these tests drive the same code the extension
// calls. The `received` body is the one the extension builds; its keys are checked against the
// generated contract fixture track_request.json.

import XCTest
import CryptoKit
@testable import EspressoNotify

/// Signs with a CryptoKit key instead of the Keychain, with the same canonical string.
private final class CryptoKitSigner: RequestSigning, @unchecked Sendable {
    let key = P256.Signing.PrivateKey()
    let deviceId: String
    private let lock = NSLock()
    private(set) var seen: [(method: String, path: String, query: [String: String], body: Data?)] = []

    init(deviceId: String) { self.deviceId = deviceId }

    func signHeaders(method: String, path: String, query: [String: String], body: Data?)
        throws -> (ts: Int64, nonce: String, sig: String, deviceId: String)? {
        lock.withLock { seen.append((method, path, query, body)) }
        let ts: Int64 = 1_700_000_000
        let nonce = "nonce-1"
        let canonical = SecureEnclaveRequestSigner.buildCanonical(
            method: method, path: path, query: query, body: body, ts: ts, nonce: nonce, deviceId: deviceId)
        let signature = try key.signature(for: Data(canonical.utf8))
        return (ts, nonce, signature.rawRepresentation.base64EncodedString(), deviceId)
    }
}

private struct NoKeySigner: RequestSigning {
    func signHeaders(method: String, path: String, query: [String: String], body: Data?)
        throws -> (ts: Int64, nonce: String, sig: String, deviceId: String)? { nil }
}

final class ExtensionQueueTests: XCTestCase {

    private var dir: URL!
    private var transport: StubTransport!
    private var queueFile: URL { dir.appendingPathComponent(NSEQueue.fileName) }
    private let token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_extq_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        transport = StubTransport()
        transport.setResponses([.success(204)])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    private func makeStore() -> EspressoStore {
        EspressoStore(transport: transport, container: dir,
                      pathMonitor: NeverFiringMonitor(), networkSettleDelay: 0)
    }

    private func receivedBody(_ id: UInt) throws -> Data {
        try XCTUnwrap(NSEHelpers.buildReceivedPayload(notificationId: id, pushToken: token))
    }

    private func waitForCalls(_ expected: Int) async throws {
        for _ in 0..<300 {
            if transport.calls.count >= expected { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Give a wrongful duplicate time to show up.
        try await Task.sleep(nanoseconds: 150_000_000)
    }

    private func sentBodies() -> [Data] { transport.calls.compactMap(\.request.body) }

    // MARK: - The merge

    func testAReceivedEventTheExtensionLeftReachesTheStoreOnce() async throws {
        let body = try receivedBody(8123)
        NSEQueue.append(NSEQueue.Entry(endpoint: "/v1/notifications/track", body: body), to: queueFile)
        let store = makeStore()

        await store.launch()                       // start of the app
        try await waitForCalls(1)
        await store.replay()                       // and the next return to the foreground
        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)
        try await waitForCalls(1)

        XCTAssertEqual(sentBodies(), [body], "the event is sent exactly once")
        XCTAssertEqual(transport.calls.first?.request.path, "/v1/notifications/track")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path), "the extension file is emptied")
        let queued = await store.queueCount
        XCTAssertEqual(queued, 0)
    }

    func testAnEntryWrittenWhileTheAppIsInTheBackgroundIsMergedOnTheNextForeground() async throws {
        let store = makeStore()
        await store.start()                        // the app is running; the queue is empty
        let body = try receivedBody(8123)
        NSEQueue.append(NSEQueue.Entry(endpoint: "/v1/notifications/track", body: body), to: queueFile)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(transport.calls.count, 0, "nothing merges until a trigger fires")

        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)
        try await waitForCalls(1)

        XCTAssertEqual(sentBodies(), [body])
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path))
    }

    func testTheReceivedBodyIsTheContractShape() throws {
        let body = try JSONSerialization.jsonObject(with: receivedBody(8123)) as? [String: Any]
        let accepted = Set(try ContractFixtures.object("track_request.json").keys)
        XCTAssertTrue(Set(try XCTUnwrap(body).keys).isSubset(of: accepted))
        XCTAssertEqual(body?["event"] as? String, "received")
        XCTAssertEqual(body?["notification_id"] as? Int, 8123)
        XCTAssertEqual(body?["push_token"] as? String, token)
    }

    func testEachEventIsSentOnceAndInOrder() async throws {
        let first = try receivedBody(1), second = try receivedBody(2)
        NSEQueue.append(NSEQueue.Entry(endpoint: "/v1/notifications/track", body: first), to: queueFile)
        NSEQueue.append(NSEQueue.Entry(endpoint: "/v1/notifications/track", body: second), to: queueFile)
        let store = makeStore()

        await store.launch()
        try await waitForCalls(2)

        XCTAssertEqual(sentBodies(), [first, second])
    }

    func testAnEntryAlreadyInTheQueueIsNotQueuedAgain() async throws {
        // The app persisted the entry and crashed before removing it from the extension file.
        transport.setResponses([.failure(URLError(.notConnectedToInternet))])
        let entry = NSEQueue.Entry(endpoint: "/v1/notifications/track", body: try receivedBody(8123))
        NSEQueue.append(entry, to: queueFile)
        let store = makeStore()
        await store.mergeExtensionQueue()
        let afterFirst = await store.queueCount
        XCTAssertEqual(afterFirst, 1)

        NSEQueue.append(entry, to: queueFile)      // the file still holds it
        await store.mergeExtensionQueue()

        let afterSecond = await store.queueCount
        XCTAssertEqual(afterSecond, 1, "the same event is merged once")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path))
    }

    // feature: tracking.received
    func testAnEntryTheExtensionCouldNotSendIsSentOnceAtTheNextForeground() async throws {
        let store = makeStore()
        await store.start()
        let body = try receivedBody(8123)
        NSEQueue.append(NSEQueue.Entry(endpoint: "/v1/notifications/track", body: body), to: queueFile)

        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)
        try await waitForCalls(1)
        XCTAssertEqual(sentBodies(), [body], "the first foreground sends it")

        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)
        try await waitForCalls(1)
        XCTAssertEqual(sentBodies(), [body], "a second foreground sends nothing")
    }

    // feature: tracking.received
    func testAnEntryAlreadyTakenInIsNotSentAgainWhenItComesBackWithAnotherId() async throws {
        let store = makeStore()
        await store.start()
        let body = try receivedBody(8123)
        NSEQueue.append(NSEQueue.Entry(endpoint: "/v1/notifications/track", body: body), to: queueFile)
        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)
        try await waitForCalls(1)
        XCTAssertEqual(sentBodies().count, 1)

        // The extension reports the same notification again (the push was redelivered): another
        // entry id, the same (notification id, event).
        NSEQueue.append(NSEQueue.Entry(endpoint: "/v1/notifications/track", body: body), to: queueFile)
        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)
        try await waitForCalls(1)

        XCTAssertEqual(sentBodies().count, 1, "the event is not sent twice")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path), "the duplicate leaves the file")
    }

    // feature: tracking.received
    func testAFailedSendKeepsTheEntryUntilTheNextForegroundThenSendsItOnce() async throws {
        transport.setResponses([.failure(URLError(.notConnectedToInternet)), .success(204)])
        let store = makeStore()
        await store.start()
        let body = try receivedBody(9001)
        NSEQueue.append(NSEQueue.Entry(endpoint: "/v1/notifications/track", body: body), to: queueFile)
        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)
        try await waitForCalls(1)
        let held = await store.queueCount
        XCTAssertEqual(held, 1, "the failed send stays queued")

        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)
        try await waitForCalls(2)
        let left = await store.queueCount
        XCTAssertEqual(left, 0)
        XCTAssertEqual(sentBodies().filter { $0 == body }.count, 2, "one failed try, one delivery")
        NotificationCenter.default.post(name: EspressoStore.willEnterForegroundNotification, object: nil)
        try await waitForCalls(2)
        XCTAssertEqual(sentBodies().count, 2, "nothing more after the delivery")
    }

    func testAnEntryAppendedWhileTheStoreMergesIsKept() throws {
        let a = NSEQueue.Entry(endpoint: "/v1/notifications/track", body: try receivedBody(1))
        let b = NSEQueue.Entry(endpoint: "/v1/notifications/track", body: try receivedBody(2))
        NSEQueue.append(a, to: queueFile)
        let taken = NSEQueue.entries(in: queueFile)
        NSEQueue.append(b, to: queueFile)          // the extension wrote this after the app read
        NSEQueue.remove(ids: Set(taken.map(\.id)), from: queueFile)
        XCTAssertEqual(NSEQueue.entries(in: queueFile).map(\.id), [b.id])
    }

    func testAFileWrittenBeforeIdsExistedIsStillMerged() async throws {
        // The format the extension wrote before this task: no id, base64 body, ISO 8601 date.
        let body = try receivedBody(7)
        let legacy: [[String: Any]] = [[
            "endpoint": "/v1/notifications/track",
            "body": body.base64EncodedString(),
            "attempt": 0,
            "createdAt": "2026-10-26T12:00:00Z",
        ]]
        try JSONSerialization.data(withJSONObject: legacy).write(to: queueFile)
        let store = makeStore()

        await store.launch()
        try await waitForCalls(1)

        XCTAssertEqual(sentBodies(), [body])
    }

    // MARK: - Signing in the extension

    private func request(signer: (any RequestSigning)?, body: Data) throws -> URLRequest {
        try XCTUnwrap(NSEHelpers.buildTrackURLRequest(
            baseURL: URL(string: "https://api.espressonotify.com/")!, projectId: "pk_test_abc123",
            body: body, signer: signer))
    }

    func testTheExtensionRequestIsSignedWithTheSharedKey() throws {
        let body = try receivedBody(8123)
        let signer = CryptoKitSigner(deviceId: "device-launch-1")
        let request = try request(signer: signer, body: body)

        XCTAssertEqual(request.url?.absoluteString, "https://api.espressonotify.com/v1/notifications/track")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-KM-Device-Id"), "device-launch-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-KM-Timestamp"), "1700000000")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-KM-Nonce"), "nonce-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-KM-Sig-Alg"), "ES256")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer pk_test_abc123")

        // The signature covers exactly the request the extension sends: method, path, body.
        XCTAssertEqual(signer.seen.count, 1)
        XCTAssertEqual(signer.seen.first?.method, "POST")
        XCTAssertEqual(signer.seen.first?.path, "/v1/notifications/track")
        XCTAssertEqual(signer.seen.first?.body, body)
        let canonical = SecureEnclaveRequestSigner.buildCanonical(
            method: "POST", path: "/v1/notifications/track", query: [:], body: request.httpBody,
            ts: 1_700_000_000, nonce: "nonce-1", deviceId: "device-launch-1")
        let raw = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(request.value(forHTTPHeaderField: "X-KM-Signature"))))
        XCTAssertEqual(raw.count, 64, "P1363 r||s, as the backend verifies")
        XCTAssertTrue(signer.key.publicKey.isValidSignature(
            try P256.Signing.ECDSASignature(rawRepresentation: raw), for: Data(canonical.utf8)))
    }

    func testWithoutAKeyTheExtensionRequestGoesUnsigned() throws {
        for signer in [nil, NoKeySigner()] as [(any RequestSigning)?] {
            let request = try request(signer: signer, body: try receivedBody(1))
            for header in ["X-KM-Device-Id", "X-KM-Timestamp", "X-KM-Nonce", "X-KM-Signature", "X-KM-Sig-Alg"] {
                XCTAssertNil(request.value(forHTTPHeaderField: header), header)
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer pk_test_abc123")
        }
    }

    func testTheExtensionNeedsADeviceIdToSign() {
        XCTAssertNil(NSEHelpers.makeSigner(deviceId: nil, appGroupId: "group.test.example"))
        XCTAssertNil(NSEHelpers.makeSigner(deviceId: "", appGroupId: "group.test.example"))
        XCTAssertNotNil(NSEHelpers.makeSigner(deviceId: "device-1", appGroupId: "group.test.example"))
    }

    func testTheExtensionSignerNeverMakesItsOwnKey() {
        // A tag no key carries: the extension must give up, not create the key.
        let signer = SecureEnclaveRequestSigner(
            keychainTag: Data("test.extension.\(UUID().uuidString)".utf8), deviceId: "device-1",
            accessGroup: "group.test.example", canCreateKey: false)
        XCTAssertNil(try signer.signHeaders(method: "POST", path: "/v1/notifications/track", query: [:], body: nil))
        XCTAssertThrowsError(try signer.ensureKey())
    }
}

private final class NeverFiringMonitor: NetworkPathMonitoring, @unchecked Sendable {
    func start(onSatisfied: @escaping @Sendable () -> Void) {}
    func cancel() {}
}

// feature: tracking.received
