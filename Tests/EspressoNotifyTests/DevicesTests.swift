// EspressoNotifyDevices XCTest suite.
// TDD: these tests are written BEFORE the implementation to drive the EspressoNotifyDevices design.
//
// Coverage:
//   - register: POSTs to /v1/devices/register with pushToken (camelCase), platform:"ios", provider:"apns"
//   - register: includes device_id, app_version, os_version, timezone (top-level); `language` only after setLanguage
//   - register: includes metadata sub-object with app_version, os_version, locale
//   - register: includes user.external_id and user.name when user is provided
//   - register: decodes response {success, id, user_id} via DecodingTransport and persists token in store
//   - register: THROWS on non-2xx (EspressoNotifyError.http)
//   - register: store.lastToken stays nil when register fails (failure-case state guarantee)
//   - identify: POSTs to /v1/devices/identify with pushToken (camelCase), user.external_id (required)
//   - identify: updates store.externalId after success
//   - identify: THROWS on non-2xx
//   - unregister: POSTs to /v1/devices/unregister with pushToken (camelCase)
//   - unregister: clears store.externalId (anonymizes; does NOT delete the row)
//   - unregister: THROWS on non-2xx
//   - updateMetadata: PUTs to /v1/devices/metadata with push_token (snake_case) and metadata dict
//   - updateMetadata: THROWS on non-2xx
//   - identity state machine: ANONYMOUS → IDENTIFIED on identify
//   - identity state machine: IDENTIFIED → ANONYMOUS on unregister
//   - identity state machine: re-identify (IDENTIFIED → IDENTIFIED with new id)
//
// Contract refs:
//   - endpoint table (mutations THROW), identity state machine
//   - JSON tag quirk: register/identify/unregister → pushToken (camelCase);
//     metadata PUT → push_token (snake_case)
//   - provider sent for all known cases (.apns → "apns", .fcm → "fcm")

import XCTest
@testable import EspressoNotify

// MARK: - RecordingTransport
// A transport stub that records the last request and can be programmed to return
// specific status codes or errors. Reuses the same serialisation approach as StubTransport
// in EspressoStoreTests.swift, but adds response-body support so register can decode
// the {success, id, user_id} response.

final class RecordingTransport: EspressoTransporting {
    struct Recorded: Sendable {
        let request: EspressoRequest
        let op: String
    }

    nonisolated(unsafe) private(set) var calls: [Recorded] = []
    nonisolated(unsafe) var nextStatusCode: Int = 200
    nonisolated(unsafe) var nextResponseBody: Data = Data()
    nonisolated(unsafe) var nextError: Error? = nil

    private let q = DispatchQueue(label: "RecordingTransport.q")

    func setNext(status: Int, body: Data = Data()) {
        q.sync {
            nextStatusCode = status
            nextResponseBody = body
            nextError = nil
        }
    }

    func setNextError(_ error: Error) {
        q.sync {
            nextError = error
        }
    }

    // EspressoTransporting conformance

    @discardableResult
    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        let call = Recorded(request: request, op: op)
        q.sync { calls.append(call) }
        let (status, body, err) = q.sync { (nextStatusCode, nextResponseBody, nextError) }
        if let err { throw EspressoNotifyError.transport(err) }
        guard (200..<300).contains(status) else {
            throw EspressoNotifyError.http(status: status, code: nil, retryAfter: nil, path: request.path)
        }
        _ = body // body would be used by higher-level callers that decode JSON separately
        return status
    }

    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }
}

// MARK: - RecordingTransportWithBody
// Variant that also returns a body so the EspressoNotifyDevices layer can decode JSON responses.
// The real EspressoTransport exposes send(_:op:) returning only Int — so the EspressoNotifyDevices
// layer must use a separate method to get the decoded body. In the real implementation,
// EspressoNotifyDevices calls transport.send and also uses a decode helper.
// We introduce a sendDecoding helper on the transport level.

/// Transport that returns both a status code and a decodable body.
/// EspressoNotifyDevices needs to decode {success, id, user_id} from POST /register.
/// Conforms to EspressoTransportingWithBody so register() exercises the sendDecodable path.
final class DecodingTransport: EspressoTransportingWithBody {
    struct Recorded: Sendable {
        let request: EspressoRequest
        let op: String
    }

    nonisolated(unsafe) private(set) var calls: [Recorded] = []
    nonisolated(unsafe) var nextStatusCode: Int = 200
    nonisolated(unsafe) var nextResponseBody: Data = Data("{\"success\":true,\"id\":42,\"user_id\":0}".utf8)
    nonisolated(unsafe) var nextError: Error? = nil

    private let q = DispatchQueue(label: "DecodingTransport.q")

    func setNext(status: Int, body: Data? = nil) {
        q.sync {
            nextStatusCode = status
            if let body { nextResponseBody = body }
            nextError = nil
        }
    }

    func setNextError(_ error: Error) {
        q.sync { nextError = error }
    }

    // EspressoTransportingWithBody / EspressoTransporting conformance

    @discardableResult
    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        let call = Recorded(request: request, op: op)
        q.sync { calls.append(call) }
        let (status, _, err) = q.sync { (nextStatusCode, nextResponseBody, nextError) }
        if let err { throw EspressoNotifyError.transport(err) }
        guard (200..<300).contains(status) else {
            throw EspressoNotifyError.http(status: status, code: nil, retryAfter: nil, path: request.path)
        }
        return status
    }

    func sendDecodable<T: Decodable>(_ request: EspressoRequest, op: String) async throws -> T {
        _ = try await send(request, op: op)
        let body = q.sync { nextResponseBody }
        return try JSONDecoder().decode(T.self, from: body)
    }

    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }
}

// MARK: - Helpers

private func makeStore(transport: any EspressoTransporting) -> EspressoStore {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("espresso_devices_test_\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    return EspressoStore(transport: transport, container: tmp)
}

private func makeDeviceInfo(deviceId: String = "test-device-id") -> DeviceInfo {
    DeviceInfo(
        deviceId: deviceId,
        appVersion: "1.0.0",
        osVersion: "17.0",
        timezone: "America/Sao_Paulo",
        locale: "pt-BR"
    )
}

// MARK: - Test Suite

final class DevicesTests: XCTestCase {

    // MARK: register — request payload
    // Happy-path register tests use DecodingTransport so the sendDecodable production path
    // (EspressoTransportingWithBody branch in EspressoNotifyDevices.register) is exercised in tests.

    func testRegisterPostsToCorrectPath() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        let deviceInfo = makeDeviceInfo()
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: deviceInfo, provider: .apns)

        _ = try await devices.register(token: "apns-token-hex")

        let call = try XCTUnwrap(transport.calls.first)
        XCTAssertEqual(call.request.path, "/v1/devices/register")
        XCTAssertEqual(call.request.method, "POST")
    }

    func testRegisterBodyContainsPushTokenCamelCase() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        _ = try await devices.register(token: "apns-hex-token-123")

        let call = try XCTUnwrap(transport.calls.first)
        let body = try XCTUnwrap(call.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]

        // CRITICAL: contract says camelCase "pushToken" NOT "push_token"
        XCTAssertEqual(json["pushToken"] as? String, "apns-hex-token-123",
                       "register must send pushToken (camelCase)")
        XCTAssertNil(json["push_token"],
                     "register must NOT send push_token (snake_case is only for metadata PUT)")
    }

    func testRegisterBodyContainsPlatformIos() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        _ = try await devices.register(token: "token")

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertEqual(json["platform"] as? String, "ios")
    }

    func testRegisterBodyContainsProviderApnsWhenProviderIsApns() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        _ = try await devices.register(token: "token")

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertEqual(json["provider"] as? String, "apns",
                       "provider:apns must be sent for .apns config (omitting → expo → never delivered)")
    }

    func testRegisterBodyContainsProviderFcmWhenProviderIsFcm() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        // FCM variant (iOS + Firebase)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .fcm)

        _ = try await devices.register(token: "fcm-token")

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertEqual(json["provider"] as? String, "fcm")
    }

    func testRegisterBodyContainsDeviceMetadataFields() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        let info = DeviceInfo(deviceId: "my-device-id", appVersion: "2.3.4",
                              osVersion: "17.1", timezone: "America/New_York", locale: "en-US")
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)

        _ = try await devices.register(token: "token")

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertEqual(json["device_id"] as? String, "my-device-id")
        XCTAssertEqual(json["app_version"] as? String, "2.3.4")
        XCTAssertEqual(json["os_version"] as? String, "17.1")
        XCTAssertEqual(json["timezone"] as? String, "America/New_York")
        XCTAssertNil(json["language"], "the top-level language is the choice of the app: the device language goes in metadata.locale")
    }

    /// The register body carries app_version and os_version top-level AND in the metadata sub-object,
    /// and the locale (BCP-47) in the metadata sub-object under the "locale" key.
    func testRegisterBodyContainsMetadataSubObject() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        let info = DeviceInfo(deviceId: "dev-id", appVersion: "3.1.0",
                              osVersion: "17.2", timezone: "America/New_York", locale: "en-US")
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)

        _ = try await devices.register(token: "token")

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let metadata = try XCTUnwrap(json["metadata"] as? [String: Any],
                                     "register must include a 'metadata' sub-object")
        XCTAssertEqual(metadata["app_version"] as? String, "3.1.0",
                       "metadata must include app_version")
        XCTAssertEqual(metadata["os_version"] as? String, "17.2",
                       "metadata must include os_version")
        XCTAssertEqual(metadata["locale"] as? String, "en-US",
                       "metadata must include locale key with BCP-47 value")
    }

    /// Metadata sub-object omits app_version when DeviceInfo.appVersion is nil.
    func testRegisterMetadataSubObjectOmitsAppVersionWhenNil() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        // appVersion = nil simulates a test-host without CFBundleShortVersionString
        let info = DeviceInfo(deviceId: "dev-id", appVersion: nil,
                              osVersion: "17.2", timezone: "UTC", locale: "en-US")
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)

        _ = try await devices.register(token: "token")

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let metadata = try XCTUnwrap(json["metadata"] as? [String: Any])
        XCTAssertNil(metadata["app_version"],
                     "metadata must omit app_version key when appVersion is nil")
        XCTAssertEqual(metadata["os_version"] as? String, "17.2")
        XCTAssertEqual(metadata["locale"] as? String, "en-US")
    }

    func testRegisterBodyContainsUserTraitsWhenProvided() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        _ = try await devices.register(
            token: "token",
            user: EspressoNotifyUserTraits(externalId: "user-123", name: "Alice")
        )

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let user = try XCTUnwrap(json["user"] as? [String: Any])
        XCTAssertEqual(user["external_id"] as? String, "user-123")
        XCTAssertEqual(user["name"] as? String, "Alice")
    }

    func testRegisterOmitsUserKeyWhenNotProvided() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        _ = try await devices.register(token: "token")

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertNil(json["user"], "user key must not be present when no user traits given")
    }

    // MARK: register — store persistence and decode path

    /// Exercises the sendDecodable production path: DecodingTransport.sendDecodable decodes
    /// {success, id, user_id} and EspressoNotifyDevices.register persists the token in store on success.
    func testRegisterDecodesResponseAndPersistsTokenInStore() async throws {
        let transport = DecodingTransport()
        // Default nextResponseBody is {"success":true,"id":42,"user_id":0}
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        _ = try await devices.register(token: "my-apns-token")

        let lastToken = await store.lastToken
        XCTAssertEqual(lastToken, "my-apns-token",
                       "register must persist token in store after decoding {success, id, user_id}")
    }

    // MARK: register — THROW on failure + store invariants

    // MARK: register — THROW on failure

    func testRegisterThrowsOn401() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        transport.setNext(status: 401)
        do {
            _ = try await devices.register(token: "token")
            XCTFail("register must throw on 401")
        } catch EspressoNotifyError.http(let status, _, _, let path) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(path, "/v1/devices/register")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRegisterThrowsOn500() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        transport.setNext(status: 500)
        do {
            _ = try await devices.register(token: "token")
            XCTFail("register must throw on 500")
        } catch EspressoNotifyError.http(let status, _, _, _) {
            XCTAssertEqual(status, 500)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRegisterDoesNotEnqueueOnFailure() async throws {
        // Mutations NEVER go through the silent queue
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        transport.setNext(status: 503)
        _ = try? await devices.register(token: "token")

        let count = await store.queueCount
        XCTAssertEqual(count, 0, "register failure must NOT enqueue — it must throw directly")
    }

    /// Verifies the failure-case state guarantee: store.lastToken must remain nil
    /// when register() throws. setLastToken is called AFTER the transport call (EspressoNotifyDevices.swift),
    /// so a transport error or non-2xx must not update the store.
    func testRegisterDoesNotPersistTokenOnFailure() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        // Confirm store starts empty
        let before = await store.lastToken
        XCTAssertNil(before, "store.lastToken must be nil before any register call")

        transport.setNext(status: 401)
        _ = try? await devices.register(token: "should-not-be-stored")

        let after = await store.lastToken
        XCTAssertNil(after,
                     "store.lastToken must remain nil when register() throws (token must not be persisted on failure)")
    }

    // MARK: identify — request payload

    func testIdentifyPostsToCorrectPath() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        // Prime the store with a token so identify can use it
        await store.setLastToken("current-token")
        transport.setNext(status: 200, body: Data("{\"success\":true,\"user_id\":7,\"external_id\":\"u-1\"}".utf8))
        try await devices.identify(externalId: "u-1")

        let call = try XCTUnwrap(transport.calls.first)
        XCTAssertEqual(call.request.path, "/v1/devices/identify")
        XCTAssertEqual(call.request.method, "POST")
        XCTAssertEqual(call.op, "identify")
    }

    func testIdentifyBodyContainsPushTokenCamelCase() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        await store.setLastToken("the-push-token")
        transport.setNext(status: 200, body: Data("{\"success\":true,\"user_id\":7,\"external_id\":\"u-1\"}".utf8))
        try await devices.identify(externalId: "u-1")

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        // identify uses camelCase pushToken (the token API)
        XCTAssertEqual(json["pushToken"] as? String, "the-push-token",
                       "identify must send pushToken (camelCase)")
    }

    func testIdentifyBodyContainsExternalId() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        await store.setLastToken("token")
        transport.setNext(status: 200, body: Data("{\"success\":true,\"user_id\":7,\"external_id\":\"user-xyz\"}".utf8))
        try await devices.identify(externalId: "user-xyz", user: EspressoNotifyUserTraits(name: "Bob"))

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let user = try XCTUnwrap(json["user"] as? [String: Any])
        XCTAssertEqual(user["external_id"] as? String, "user-xyz")
        XCTAssertEqual(user["name"] as? String, "Bob")
    }

    // MARK: identify — state machine

    func testIdentifyUpdatesExternalIdInStore() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        await store.setLastToken("token")
        transport.setNext(status: 200, body: Data("{\"success\":true,\"user_id\":7,\"external_id\":\"alice\"}".utf8))
        try await devices.identify(externalId: "alice")

        let externalId = await store.externalId
        XCTAssertEqual(externalId, "alice",
                       "identify must persist externalId in store (ANONYMOUS → IDENTIFIED)")
    }

    func testReIdentifyUpdatesExternalIdInStore() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        // Start identified as "alice"
        await store.setLastToken("token")
        await store.setExternalId("alice")

        transport.setNext(status: 200, body: Data("{\"success\":true,\"user_id\":8,\"external_id\":\"bob\"}".utf8))
        try await devices.identify(externalId: "bob")

        let externalId = await store.externalId
        XCTAssertEqual(externalId, "bob",
                       "re-identify must update externalId (IDENTIFIED[alice] → IDENTIFIED[bob])")
    }

    // MARK: identify — THROW on failure

    func testIdentifyThrowsOn404() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        await store.setLastToken("token")
        transport.setNext(status: 404)
        do {
            try await devices.identify(externalId: "u-1")
            XCTFail("identify must throw on 404")
        } catch EspressoNotifyError.http(let status, _, _, let path) {
            XCTAssertEqual(status, 404)
            XCTAssertEqual(path, "/v1/devices/identify")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testIdentifyThrowsOn409() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        await store.setLastToken("token")
        transport.setNext(status: 409)
        do {
            try await devices.identify(externalId: "u-1")
            XCTFail("identify must throw on 409")
        } catch EspressoNotifyError.http(let status, _, _, _) {
            XCTAssertEqual(status, 409)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: unregister — request payload

    func testUnregisterPostsToCorrectPath() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        transport.setNext(status: 200, body: Data("{\"success\":true}".utf8))
        try await devices.unregister(token: "the-token")

        let call = try XCTUnwrap(transport.calls.first)
        XCTAssertEqual(call.request.path, "/v1/devices/unregister")
        XCTAssertEqual(call.request.method, "POST")
        XCTAssertEqual(call.op, "unregister")
    }

    func testUnregisterBodyContainsPushTokenCamelCase() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        transport.setNext(status: 200, body: Data("{\"success\":true}".utf8))
        try await devices.unregister(token: "unregister-token")

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        // unregister uses camelCase pushToken (the token API)
        XCTAssertEqual(json["pushToken"] as? String, "unregister-token",
                       "unregister must send pushToken (camelCase) NOT push_token")
        XCTAssertNil(json["push_token"],
                     "unregister must NOT send push_token (snake_case is only for metadata PUT)")
    }

    // MARK: unregister — state machine (anonymizes, does NOT delete row)

    func testUnregisterClearsExternalIdInStore() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        // Start identified
        await store.setExternalId("alice")
        transport.setNext(status: 200, body: Data("{\"success\":true}".utf8))
        try await devices.unregister(token: "token")

        let externalId = await store.externalId
        XCTAssertNil(externalId,
                     "unregister must clear externalId (IDENTIFIED → ANONYMOUS)")
    }

    // MARK: unregister — THROW on failure

    func testUnregisterThrowsOn404() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        transport.setNext(status: 404)
        do {
            try await devices.unregister(token: "token")
            XCTFail("unregister must throw on 404")
        } catch EspressoNotifyError.http(let status, _, _, let path) {
            XCTAssertEqual(status, 404)
            XCTAssertEqual(path, "/v1/devices/unregister")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testUnregisterThrowsOn500() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        transport.setNext(status: 500)
        do {
            try await devices.unregister(token: "token")
            XCTFail("unregister must throw on 500")
        } catch EspressoNotifyError.http(let status, _, _, _) {
            XCTAssertEqual(status, 500)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: updateMetadata — request payload

    func testUpdateMetadataPutsToCorrectPath() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        await store.setLastToken("token")
        transport.setNext(status: 200, body: Data("{\"success\":true}".utf8))
        try await devices.updateMetadata(["key": "value"])

        let call = try XCTUnwrap(transport.calls.first)
        XCTAssertEqual(call.request.path, "/v1/devices/metadata")
        // PUT (not POST)
        XCTAssertEqual(call.request.method, "PUT")
        XCTAssertEqual(call.op, "metadata")
    }

    func testUpdateMetadataBodyContainsPushTokenSnakeCase() async throws {
        // CRITICAL: metadata PUT uses snake_case push_token (NOT pushToken)
        // per the token API
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let info = makeDeviceInfo(deviceId: "device-xyz")
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)

        await store.setLastToken("snake-case-token")
        transport.setNext(status: 200, body: Data("{\"success\":true}".utf8))
        try await devices.updateMetadata(["color": "blue"])

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]

        // Metadata PUT uses snake_case push_token
        XCTAssertEqual(json["push_token"] as? String, "snake-case-token",
                       "updateMetadata must send push_token (snake_case) NOT pushToken")
        XCTAssertNil(json["pushToken"],
                     "updateMetadata must NOT send pushToken (camelCase is for register/identify/unregister)")
    }

    func testUpdateMetadataBodyContainsMetadataDict() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        await store.setLastToken("token")
        transport.setNext(status: 200, body: Data("{\"success\":true}".utf8))
        try await devices.updateMetadata(["plan": "pro", "trial": true])

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let meta = try XCTUnwrap(json["metadata"] as? [String: Any])
        XCTAssertEqual(meta["plan"] as? String, "pro")
        XCTAssertEqual(meta["trial"] as? Bool, true)
    }

    // MARK: updateMetadata — THROW on failure

    func testUpdateMetadataThrowsOn401() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        await store.setLastToken("token")
        transport.setNext(status: 401)
        do {
            try await devices.updateMetadata(["k": "v"])
            XCTFail("updateMetadata must throw on 401")
        } catch EspressoNotifyError.http(let status, _, _, let path) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(path, "/v1/devices/metadata")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: Keychain integration through EspressoNotifyDevices.register()
    //
    // Acceptance criterion: "pushToken written by app is readable by NSE" (via KeychainStore).
    // These tests exercise the register() → KeychainStore.set(pushToken) →
    // KeychainStore.set(signingSecret) path end-to-end using a real KeychainStore (non-nil).
    // The keychainStore parameter was previously nil in all DevicesTests, making
    // keychainStore?.set(...) a silent no-op — these tests close that gap.

    /// Register with a DecodingTransport that returns signing_secret → assert both
    /// pushToken AND signingSecret land in KeychainStore.
    func testRegisterWritesPushTokenToKeychainStore() async throws {
        let transport = DecodingTransport()
        // Return a register response that includes signing_secret.
        let responseBody = Data(
            "{\"success\":true,\"id\":42,\"user_id\":0,\"signing_secret\":\"hmac-secret-abc==\"}".utf8
        )
        transport.setNext(status: 200, body: responseBody)

        let store = makeStore(transport: transport)
        // Use a unique isolated service so this test does not pollute other keychain items.
        let keychainStore = KeychainStore(
            service: "com.espresso.test.devices.ios23.\(UUID().uuidString)",
            accessGroup: nil,
            backend: InMemoryKeychainBackend()
        )

        let devices = EspressoNotifyDevices(
            transport: transport,
            store: store,
            deviceInfo: makeDeviceInfo(),
            provider: .apns,
            keychainStore: keychainStore
        )

        _ = try await devices.register(token: "apns-token-for-keychain-test")

        let persistedToken = keychainStore.string(forKey: KeychainStore.Keys.pushToken)
        XCTAssertEqual(
            persistedToken, "apns-token-for-keychain-test",
            "register() must write the push token to KeychainStore"
        )
    }

    func testRegisterWritesSigningSecretToKeychainStoreWhenPresent() async throws {
        let transport = DecodingTransport()
        let responseBody = Data(
            "{\"success\":true,\"id\":42,\"user_id\":0,\"signing_secret\":\"hmac-secret-xyz==\"}".utf8
        )
        transport.setNext(status: 200, body: responseBody)

        let store = makeStore(transport: transport)
        let keychainStore = KeychainStore(
            service: "com.espresso.test.devices.ios23.\(UUID().uuidString)",
            accessGroup: nil,
            backend: InMemoryKeychainBackend()
        )

        let devices = EspressoNotifyDevices(
            transport: transport,
            store: store,
            deviceInfo: makeDeviceInfo(),
            provider: .apns,
            keychainStore: keychainStore
        )

        _ = try await devices.register(token: "apns-token")

        let persistedSecret = keychainStore.string(forKey: KeychainStore.Keys.signingSecret)
        XCTAssertEqual(
            persistedSecret, "hmac-secret-xyz==",
            "register() must write signing_secret to KeychainStore synchronously"
        )
    }

    /// When the register response does NOT include signing_secret (absent or empty),
    /// the existing Keychain value must not be clobbered.
    func testRegisterDoesNotWriteSigningSecretWhenAbsentInResponse() async throws {
        let transport = DecodingTransport()
        // No signing_secret field in the response.
        let responseBody = Data(
            "{\"success\":true,\"id\":42,\"user_id\":0}".utf8
        )
        transport.setNext(status: 200, body: responseBody)

        let store = makeStore(transport: transport)
        let keychainStore = KeychainStore(
            service: "com.espresso.test.devices.ios23.\(UUID().uuidString)",
            accessGroup: nil,
            backend: InMemoryKeychainBackend()
        )
        // Pre-seed a prior secret; register without a server secret must not clear it.
        keychainStore.set("prior-secret", forKey: KeychainStore.Keys.signingSecret)

        let devices = EspressoNotifyDevices(
            transport: transport,
            store: store,
            deviceInfo: makeDeviceInfo(),
            provider: .apns,
            keychainStore: keychainStore
        )

        _ = try await devices.register(token: "apns-token")

        let persistedSecret = keychainStore.string(forKey: KeychainStore.Keys.signingSecret)
        XCTAssertEqual(
            persistedSecret, "prior-secret",
            "register() must not overwrite existing signingSecret when the server does not return one"
        )
    }

    // MARK: Consent gating in EspressoNotifyDevices mutations
    //
    // When requireConsent=true and consent has NOT been given, register/identify/unregister/
    // updateMetadata must throw EspressoNotifyError.consentRequired — they must never hit the transport.
    // When consent IS given (either upfront or after setConsentGiven), they proceed normally.

    private func makeConsentStore(transport: any EspressoTransporting, consentGiven: Bool = false) -> EspressoStore {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("espresso_devices_consent_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let store = EspressoStore(transport: transport, container: tmp, requireConsent: true)
        if consentGiven {
            // Pre-seed consent without persistence (test isolation — no real Keychain write needed)
            Task { await store.setConsentGranted(true) }
        }
        return store
    }

    /// Consent gating: register throws consentRequired when requireConsent=true and no consent given.
    func testRegisterThrowsConsentRequiredWhenNoConsent() async throws {
        let transport = RecordingTransport()
        let store = makeConsentStore(transport: transport, consentGiven: false)
        // Give the pre-seed Task a chance to run (if any)
        try? await Task.sleep(nanoseconds: 10_000_000)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        do {
            _ = try await devices.register(token: "apns-token")
            XCTFail("register must throw .consentRequired when requireConsent=true and consent not given")
        } catch EspressoNotifyError.consentRequired {
            // expected
        } catch {
            XCTFail("Expected EspressoNotifyError.consentRequired, got: \(error)")
        }

        // Transport must NOT have been called
        XCTAssertEqual(transport.calls.count, 0,
            "register must not reach transport when consent is not given")
    }

    /// Consent gating: identify throws consentRequired when requireConsent=true and no consent given.
    func testIdentifyThrowsConsentRequiredWhenNoConsent() async throws {
        let transport = RecordingTransport()
        let store = makeConsentStore(transport: transport, consentGiven: false)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)
        await store.setLastToken("token")

        do {
            try await devices.identify(externalId: "user-1")
            XCTFail("identify must throw .consentRequired when requireConsent=true and consent not given")
        } catch EspressoNotifyError.consentRequired {
            // expected
        } catch {
            XCTFail("Expected EspressoNotifyError.consentRequired, got: \(error)")
        }
        XCTAssertEqual(transport.calls.count, 0,
            "identify must not reach transport when consent is not given")
    }

    /// Consent gating: unregister throws consentRequired when requireConsent=true and no consent given.
    func testUnregisterThrowsConsentRequiredWhenNoConsent() async throws {
        let transport = RecordingTransport()
        let store = makeConsentStore(transport: transport, consentGiven: false)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        do {
            try await devices.unregister(token: "token")
            XCTFail("unregister must throw .consentRequired when requireConsent=true and consent not given")
        } catch EspressoNotifyError.consentRequired {
            // expected
        } catch {
            XCTFail("Expected EspressoNotifyError.consentRequired, got: \(error)")
        }
        XCTAssertEqual(transport.calls.count, 0,
            "unregister must not reach transport when consent is not given")
    }

    /// Consent gating: updateMetadata throws consentRequired when requireConsent=true and no consent given.
    func testUpdateMetadataThrowsConsentRequiredWhenNoConsent() async throws {
        let transport = RecordingTransport()
        let store = makeConsentStore(transport: transport, consentGiven: false)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)
        await store.setLastToken("token")

        do {
            try await devices.updateMetadata(["k": "v"])
            XCTFail("updateMetadata must throw .consentRequired when requireConsent=true and consent not given")
        } catch EspressoNotifyError.consentRequired {
            // expected
        } catch {
            XCTFail("Expected EspressoNotifyError.consentRequired, got: \(error)")
        }
        XCTAssertEqual(transport.calls.count, 0,
            "updateMetadata must not reach transport when consent is not given")
    }

    /// Consent gating: register proceeds normally when requireConsent=true AND consent IS given.
    func testRegisterProceedsWhenConsentGiven() async throws {
        let transport = DecodingTransport()
        transport.setNext(status: 200, body: Data("{\"success\":true,\"id\":1,\"user_id\":0}".utf8))
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("espresso_devices_consent_d5_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let store = EspressoStore(transport: transport, container: tmp, requireConsent: true)
        // Grant consent before calling register
        await store.setConsentGranted(true)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        // Should NOT throw
        _ = try await devices.register(token: "token-after-consent")
        XCTAssertEqual(transport.calls.count, 1,
            "register must reach transport when consent is given")
    }

    /// Consent gating: requireConsent=false → register proceeds without consent check (default).
    func testRegisterProceedsWithoutConsentCheckWhenRequireConsentFalse() async throws {
        let transport = DecodingTransport()
        transport.setNext(status: 200, body: Data("{\"success\":true,\"id\":1,\"user_id\":0}".utf8))
        let store = makeStore(transport: transport)   // requireConsent=false (default)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        // Must not throw even though no consent was explicitly given
        _ = try await devices.register(token: "token-no-consent-required")
        XCTAssertEqual(transport.calls.count, 1,
            "register must proceed when requireConsent=false (default)")
    }

    // MARK: identity state machine — full ANONYMOUS → IDENTIFIED → ANONYMOUS flow

    func testFullIdentityStateMachineFlow() async throws {
        let transport = RecordingTransport()
        let store = makeStore(transport: transport)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: makeDeviceInfo(), provider: .apns)

        // 1. Start: ANONYMOUS (no externalId)
        let initial = await store.externalId
        XCTAssertNil(initial, "Initial state should be ANONYMOUS (no externalId)")

        // 2. Register (still ANONYMOUS — just pushes token)
        await store.setLastToken("my-token")
        transport.setNext(status: 200, body: Data("{\"success\":true,\"id\":1,\"user_id\":0}".utf8))
        _ = try await devices.register(token: "my-token")
        let afterRegister = await store.externalId
        XCTAssertNil(afterRegister, "After anonymous register, state is still ANONYMOUS")

        // 3. Identify → IDENTIFIED
        transport.setNext(status: 200, body: Data("{\"success\":true,\"user_id\":10,\"external_id\":\"user-a\"}".utf8))
        try await devices.identify(externalId: "user-a")
        let afterIdentify = await store.externalId
        XCTAssertEqual(afterIdentify, "user-a", "After identify, state is IDENTIFIED")

        // 4. Unregister → ANONYMOUS
        transport.setNext(status: 200, body: Data("{\"success\":true}".utf8))
        try await devices.unregister(token: "my-token")
        let afterUnregister = await store.externalId
        XCTAssertNil(afterUnregister, "After unregister, state is ANONYMOUS again")
    }
}

// feature: registration.register
// feature: registration.sdk-marker
// feature: registration.device-id
// feature: registration.dedupe
// feature: identity.logout
