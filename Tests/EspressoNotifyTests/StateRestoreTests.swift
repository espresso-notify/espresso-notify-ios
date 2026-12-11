// The push token, the external id and the device id come back from the
// Keychain when the app relaunches, before any event is built.
//
// "Launch 1" writes the Keychain the way `register` and `identify` do (through the real
// EspressoNotifyDevices over a recording transport); "launch 2" is a new store and a new
// EspressoNotifyDevices over the same in-memory keychain and a fresh container.

import XCTest
@testable import EspressoNotify

final class StateRestoreTests: XCTestCase {

    private let token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"

    private func container() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_restore_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func keychain(_ backend: InMemoryKeychainBackend) -> KeychainStore {
        KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: backend)
    }

    private let info = DeviceInfo(deviceId: "device-launch-1", appVersion: "1.0.0", osVersion: "17.0",
                                  timezone: "America/Sao_Paulo", locale: "pt-BR")

    /// Launch 1: register a token and identify a user, as the app does after granting permission.
    private func firstLaunch(_ backend: InMemoryKeychainBackend) async throws {
        let transport = DecodingTransport()
        let kc = keychain(backend)
        let store = EspressoStore(transport: transport, container: try container(), keychainStore: kc)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info,
                                            keychainStore: kc)
        try await devices.register(token: token)
        try await devices.identify(externalId: "user-1001")
        kc.set("device-launch-1", forKey: KeychainStore.Keys.deviceId)
    }

    func testTokenExternalIdAndDeviceIdAreRestored() async throws {
        let backend = InMemoryKeychainBackend()
        try await firstLaunch(backend)

        let relaunched = EspressoStore(transport: StubTransport(), container: try container(),
                                       keychainStore: keychain(backend))

        let restoredToken = await relaunched.lastToken
        let restoredUser = await relaunched.externalId
        let restoredDevice = await relaunched.deviceId
        XCTAssertEqual(restoredToken, token)
        XCTAssertEqual(restoredUser, "user-1001")
        XCTAssertEqual(restoredDevice, "device-launch-1")
    }

    func testTheDeviceIdGivenAtInitWinsOverTheKeychain() async throws {
        let backend = InMemoryKeychainBackend()
        keychain(backend).set("from-keychain", forKey: KeychainStore.Keys.deviceId)
        let store = EspressoStore(transport: StubTransport(), container: try container(),
                                  deviceId: "from-device-info", keychainStore: keychain(backend))
        let id = await store.deviceId
        XCTAssertEqual(id, "from-device-info")
    }

    func testAnEmptyKeychainRestoresNothing() async throws {
        let store = EspressoStore(transport: StubTransport(), container: try container(),
                                  keychainStore: keychain(InMemoryKeychainBackend()))
        let lastToken = await store.lastToken
        let externalId = await store.externalId
        let deviceId = await store.deviceId
        XCTAssertNil(lastToken)
        XCTAssertNil(externalId)
        XCTAssertNil(deviceId)

        // An empty value is no value.
        let backend = InMemoryKeychainBackend()
        keychain(backend).set("", forKey: KeychainStore.Keys.pushToken)
        let blank = EspressoStore(transport: StubTransport(), container: try container(),
                                  keychainStore: keychain(backend))
        let blankToken = await blank.lastToken
        XCTAssertNil(blankToken)
    }

    func testAnEventAfterRelaunchCarriesTheToken() async throws {
        let backend = InMemoryKeychainBackend()
        try await firstLaunch(backend)

        let transport = StubTransport()
        transport.setResponses([.success(204)])
        let store = EspressoStore(transport: transport, container: try container(), keychainStore: keychain(backend))
        EventTracker(store: store).trackOpen(8123)

        let body = try await sentBody(transport, path: "/v1/notifications/track")
        XCTAssertEqual(body["push_token"] as? String, token)
        XCTAssertEqual(body["event"] as? String, "opened")
        XCTAssertEqual(body["notification_id"] as? Int, 8123)
        // The wire shape is the generated contract: no key the backend does not know.
        let accepted = Set(try ContractFixtures.object("track_request.json").keys)
        XCTAssertTrue(Set(body.keys).isSubset(of: accepted), "unknown keys: \(Set(body.keys).subtracting(accepted))")
    }

    func testIdentifyAndMetadataAfterRelaunchCarryTheToken() async throws {
        let backend = InMemoryKeychainBackend()
        try await firstLaunch(backend)

        let transport = RecordingTransport()
        let kc = keychain(backend)
        let store = EspressoStore(transport: transport, container: try container(), keychainStore: kc)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, keychainStore: kc)

        try await devices.identify(externalId: "user-1001")
        try await devices.updateMetadata(["plan": "pro"])

        let identify = try XCTUnwrap(transport.calls.first { $0.request.path == "/v1/devices/identify" })
        let identifyBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(identify.request.body)) as? [String: Any])
        XCTAssertEqual(identifyBody["pushToken"] as? String, token)
        let metadata = try XCTUnwrap(transport.calls.first { $0.request.path == "/v1/devices/metadata" })
        let metadataBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(metadata.request.body)) as? [String: Any])
        XCTAssertEqual(metadataBody["push_token"] as? String, token)
    }

    func testARotationAcrossLaunchesIsSeen() async throws {
        let backend = InMemoryKeychainBackend()
        try await firstLaunch(backend)

        let transport = DecodingTransport()
        let kc = keychain(backend)
        let store = EspressoStore(transport: transport, container: try container(), keychainStore: kc)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, keychainStore: kc)
        let observer = TokenRefreshObserver(devices: devices, store: store, deviceId: info.deviceId)

        await observer.onApnsToken("ffff" + token.dropFirst(4))

        let paths = transport.calls.map(\.request.path)
        XCTAssertEqual(paths.first, "/v1/devices/unregister", "the old token is replaced, not forgotten")
        let unregister = try XCTUnwrap(transport.calls.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(unregister.request.body)) as? [String: Any])
        XCTAssertEqual(body["pushToken"] as? String, token)
    }

    func testTheRuntimeRestoresFromItsOwnKeychain() async throws {
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil }
        let backend = InMemoryKeychainBackend()
        let kc = keychain(backend)
        kc.set(token, forKey: KeychainStore.Keys.pushToken)
        kc.set("user-1001", forKey: KeychainStore.Keys.identity)

        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: backend)

        let store = try XCTUnwrap(EspressoNotify.runtime?.store)
        let restoredToken = await store.lastToken
        let restoredUser = await store.externalId
        XCTAssertEqual(restoredToken, token)
        XCTAssertEqual(restoredUser, "user-1001")
    }

    // MARK: - helpers

    /// The JSON body of the first call to `path`, waiting for the fire-and-forget task to send it.
    private func sentBody(_ transport: StubTransport, path: String) async throws -> [String: Any] {
        for _ in 0..<200 {
            if let call = transport.calls.first(where: { $0.request.path == path }) {
                let data = try XCTUnwrap(call.request.body)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("no request reached \(path)")
        return [:]
    }
}

// feature: identity.persisted-external-id
