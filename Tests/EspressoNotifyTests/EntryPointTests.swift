// The public entry point `EspressoNotify`.
//
// Outcomes under test:
//   - `EspressoNotify.version` is "0.1.0" and every request carries `X-Espresso-SDK: ios/0.1.0`.
//   - `initialize` with an invalid project key throws a typed error, never crashes, and leaves
//     the SDK uninitialized.
//   - A call that needs the runtime, made before `initialize`, throws a typed error.
//   - `EspressoNotify.devices` returns one cached instance.

import XCTest
@testable import EspressoNotify

final class EntryPointTests: XCTestCase {

    override func setUp() {
        super.setUp()
        EspressoNotify.runtime = nil
        StubURLProtocol.stubbedStatusCode = 200
        StubURLProtocol.stubbedData = Data()
        StubURLProtocol.lastRequest = nil
        StubURLProtocol.stubbedError = nil
    }

    override func tearDown() {
        EspressoNotify.runtime = nil
        super.tearDown()
    }

    // MARK: - Version and header

    func testVersionIs010() {
        XCTAssertEqual(EspressoNotify.version, "0.1.0")
    }

    func testSendCarriesTheSDKHeaderOnGetAndPost() async throws {
        let transport = try EspressoTransport.stubbed()

        try await transport.send(EspressoRequest(method: "GET", path: "/v1/notifications/categories"), op: "categories")
        XCTAssertEqual(StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Espresso-SDK"), "ios/0.1.0")

        StubURLProtocol.lastRequest = nil
        let body = try JSONSerialization.data(withJSONObject: ["event": "opened"])
        try await transport.send(EspressoRequest(method: "POST", path: "/v1/notifications/track", body: body), op: "track")
        XCTAssertEqual(StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Espresso-SDK"), "ios/0.1.0")
    }

    func testSendDecodableCarriesTheSDKHeader() async throws {
        StubURLProtocol.stubbedData = try ContractFixtures.body("register_response.json")
        let transport = try EspressoTransport.stubbed()

        let reply: RegisterResponse = try await transport.sendDecodable(
            EspressoRequest(method: "POST", path: "/v1/devices/register"), op: "register")

        XCTAssertTrue(reply.success)
        XCTAssertEqual(StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Espresso-SDK"), "ios/0.1.0")
    }

    func testExtensionTrackRequestCarriesTheSDKHeader() throws {
        let request = try XCTUnwrap(NSEHelpers.buildTrackURLRequest(
            baseURL: URL(string: "https://api.espressonotify.com")!,
            projectId: "pk_test_abc123",
            body: Data("{}".utf8)))
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Espresso-SDK"), "ios/0.1.0")
    }

    // MARK: - initialize with an invalid key

    func testInitializeWithSecretKeyThrowsInvalidProjectId() {
        XCTAssertThrowsError(
            try EspressoNotify.initialize(EspressoConfig(projectId: "sk_live_secret"),
                                          keychainBackend: InMemoryKeychainBackend())
        ) { error in
            guard case EspressoNotifyError.invalidProjectId = error else {
                return XCTFail("Expected invalidProjectId, got \(error)")
            }
        }
        XCTAssertFalse(EspressoNotify.isInitialized, "a failed initialize must leave the SDK uninitialized")
    }

    func testInitializeWithEmptyKeyThrowsInvalidProjectId() {
        XCTAssertThrowsError(
            try EspressoNotify.initialize(EspressoConfig(projectId: ""),
                                          keychainBackend: InMemoryKeychainBackend())
        ) { error in
            guard case EspressoNotifyError.invalidProjectId = error else {
                return XCTFail("Expected invalidProjectId, got \(error)")
            }
        }
        XCTAssertFalse(EspressoNotify.isInitialized)
    }

    func testInitializeAfterAFailedInitializeStillWorks() throws {
        XCTAssertThrowsError(
            try EspressoNotify.initialize(EspressoConfig(projectId: "sk_live_secret"),
                                          keychainBackend: InMemoryKeychainBackend()))
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"),
                                      keychainBackend: InMemoryKeychainBackend())
        XCTAssertTrue(EspressoNotify.isInitialized)
    }

    // MARK: - Calls before initialize

    private func assertNotInitialized(_ error: Error, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        guard case EspressoNotifyError.notInitialized = error else {
            return XCTFail("\(what): expected notInitialized, got \(error)", file: file, line: line)
        }
    }

    func testPropertiesThrowNotInitializedBeforeInitialize() {
        XCTAssertThrowsError(try EspressoNotify.devices) { self.assertNotInitialized($0, "devices") }
        XCTAssertThrowsError(try EspressoNotify.apns) { self.assertNotInitialized($0, "apns") }
        XCTAssertThrowsError(try EspressoNotify.notificationDelegate) { self.assertNotInitialized($0, "notificationDelegate") }
    }

    func testAsyncCallsThrowNotInitializedBeforeInitialize() async {
        do { _ = try await EspressoNotify.requestPermission(); XCTFail("requestPermission must throw") }
        catch { assertNotInitialized(error, "requestPermission") }
        do { _ = try await EspressoNotify.getPermissionStatus(); XCTFail("getPermissionStatus must throw") }
        catch { assertNotInitialized(error, "getPermissionStatus") }
        do { try await EspressoNotify.forgetDevice(); XCTFail("forgetDevice must throw") }
        catch { assertNotInitialized(error, "forgetDevice") }
    }

    func testNotInitializedMessageNamesInitialize() {
        let message = EspressoNotifyError.notInitialized.errorDescription ?? ""
        XCTAssertTrue(message.contains("EspressoNotify.initialize"), "message must name the method to call: \(message)")
    }

    func testFireAndForgetCallsBeforeInitializeAreNoOps() async {
        // These are OS-callback forwarders and best-effort events; they must
        // never crash the host app when the SDK is not initialized.
        await EspressoNotify.handleDidRegister(deviceToken: Data([0x01, 0x02]))
        EspressoNotify.handleDidFailToRegister(URLError(.notConnectedToInternet))
        await EspressoNotify.registerCategories()
        EspressoNotify.setupNotificationDelegate()
        EspressoNotify.trackOpen(1)
        EspressoNotify.trackAppOpened()
        await EspressoNotify.setConsentGiven(true)
        XCTAssertFalse(EspressoNotify.isInitialized)
    }

    // MARK: - One cached devices instance

    func testDevicesReturnsTheSameInstanceOnEveryAccess() throws {
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"),
                                      keychainBackend: InMemoryKeychainBackend())
        let first = try EspressoNotify.devices
        let second = try EspressoNotify.devices
        XCTAssertTrue(first === second, "EspressoNotify.devices must return one cached instance")
    }
}

// feature: platform.sdk-version
// feature: platform.capabilities
// feature: registration.initialize
// feature: registration.permission-state
