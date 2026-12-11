// A silent push is recognised and never reported as received,
// and the registration says which SDK it comes from.
//
// Payloads: apns_silent.json (`aps: {content-available: 1}`, `notificationId: "8123"`). The
// register body is checked against register_request.json, the generated list of the fields the
// backend accepts (it carries `sdk`), and error_400_invalid_sdk.json says what the backend does
// with a marker it does not know.

import XCTest
@testable import EspressoNotify

final class SilentPushTests: XCTestCase {

    override func setUp() {
        super.setUp()
        EspressoNotify.runtime = nil
    }

    override func tearDown() {
        EspressoNotify.runtime = nil
        super.tearDown()
    }

    /// `requireConsent` makes the store hold, not send, whatever is enqueued, so an event that
    /// should not exist is visible in `consentPendingCount` and nothing reaches the network.
    private func initialize() throws -> EspressoStore {
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123", requireConsent: true),
                                      keychainBackend: InMemoryKeychainBackend())
        return try XCTUnwrap(EspressoNotify.runtime?.store)
    }

    // MARK: - handleRemoteNotification

    func testASilentPushIsRecognisedAndNothingIsTracked() async throws {
        let store = try initialize()
        let silent = try ContractFixtures.object("apns_silent.json")
        XCTAssertEqual((silent["aps"] as? [String: Any])?["content-available"] as? Int, 1)

        XCTAssertTrue(EspressoNotify.handleRemoteNotification(userInfo: silent))

        // Give a wrongful fire-and-forget `received` the time to reach the queue.
        try await Task.sleep(nanoseconds: 150_000_000)
        let queued = await store.queueCount
        let held = await store.consentPendingCount
        XCTAssertEqual(queued, 0, "a silent push is never reported as received")
        XCTAssertEqual(held, 0, "nor held back for later")
    }

    func testBothFormsOfTheIdAreRecognised() throws {
        _ = try initialize()
        XCTAssertTrue(EspressoNotify.handleRemoteNotification(userInfo: ["notificationId": "8123"]))
        XCTAssertTrue(EspressoNotify.handleRemoteNotification(userInfo: ["notification_id": NSNumber(value: 8123)]))
    }

    func testAPushThatIsNotOursIsLeftToTheHost() throws {
        _ = try initialize()
        XCTAssertFalse(EspressoNotify.handleRemoteNotification(userInfo: ["aps": ["content-available": 1]]))
        XCTAssertFalse(EspressoNotify.handleRemoteNotification(userInfo: [:]))
        XCTAssertFalse(EspressoNotify.handleRemoteNotification(userInfo: ["notificationId": "abc"]))
    }

    func testBeforeInitializeItDoesNothingAndDoesNotCrash() throws {
        XCTAssertFalse(EspressoNotify.isInitialized)
        XCTAssertFalse(EspressoNotify.handleRemoteNotification(userInfo: try ContractFixtures.object("apns_silent.json")))
    }

    // MARK: - The native SDK marker

    private let info = DeviceInfo(deviceId: "device-1", appVersion: "1.4.0", osVersion: "17.0",
                                  timezone: "America/Sao_Paulo", locale: "pt-BR")

    private func registerBody(provider: EspressoProvider) async throws -> [String: Any] {
        let transport = DecodingTransport()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_sdkmark_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = EspressoStore(transport: transport, container: dir)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: provider)
        try await devices.register(token: "a1b2c3d4", user: EspressoNotifyUserTraits(externalId: "user-1001", name: "Ana"))
        let call = try XCTUnwrap(transport.calls.first { $0.request.path == "/v1/devices/register" })
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(call.request.body)) as? [String: Any])
    }

    func testRegistrationSaysItComesFromTheNativeIosSdk() async throws {
        for provider in [EspressoProvider.apns, .fcm] {
            let body = try await registerBody(provider: provider)
            XCTAssertEqual(body["sdk"] as? String, "ios-native", "\(provider)")
            XCTAssertEqual(body["platform"] as? String, "ios")
            XCTAssertEqual(body["provider"] as? String, provider.rawValue)
        }
    }

    func testTheRegisterBodyIsTheContractShapeAndNothingElse() async throws {
        let accepted = Set(try ContractFixtures.object("register_request.json").keys)
        XCTAssertTrue(accepted.contains("sdk"), "the contract names the marker")
        let body = try await registerBody(provider: .apns)
        let unknown = Set(body.keys).subtracting(accepted)
        XCTAssertEqual(unknown, [], "fields the backend does not accept")
        // The fields of the fixture the iOS SDK fills.
        for key in ["pushToken", "platform", "provider", "device_id", "app_version", "os_version",
                    "timezone", "metadata", "user", "sdk"] {
            XCTAssertNotNil(body[key], key)
        }
        XCTAssertNil(body["language"], "language is sent only after setLanguage")
    }
}

// feature: delivery.silent-push
