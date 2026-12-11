// The core registers a token with the provider that issued it, so
// EspressoNotifyFCM can hand over a Firebase token as `fcm` and an APNs token is never sent as `fcm`.
//
//   - register(token:provider:) sends the given provider; without it, the configured one
//   - with provider .fcm configured, the APNs token registers nothing; with .apns it registers as apns
//   - handlePushToken(_:provider:) registers an FCM token verbatim as fcm, and a rotation of it
//     releases the old token, registers the new one as fcm and identifies the user again
//   - nothing is sent without consent; the held token keeps its provider
//
// The FCM package itself (EspressoNotifyFCM) is not built in this tree, so the part that
// fakes Firebase Messaging is not here; these tests are the core side it calls. The FCM token is the
// one of the generated fixture register_request.json (a registration-token shape, 100+ chars).

import XCTest
@testable import EspressoNotify

final class ProviderTokenTests: XCTestCase {

    private var fixture: [String: Any] = [:]
    private var fcmToken: String { fixture["pushToken"] as! String }
    private let apnsHex = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"

    override func setUpWithError() throws {
        try super.setUpWithError()
        fixture = try ContractFixtures.object("register_request.json")
        WireStub.reset()
        EspressoNotify.runtime = nil
    }

    override func tearDown() {
        EspressoNotify.runtime = nil
        WireStub.reset()
        super.tearDown()
    }

    private var info: DeviceInfo {
        DeviceInfo(deviceId: fixture["device_id"] as! String, appVersion: "1.0.0", osVersion: "17.0", timezone: "UTC", locale: "en-US")
    }

    private func devices(_ provider: EspressoProvider, _ transport: ScriptedTransport) throws -> (EspressoNotifyDevices, TokenRefreshObserver) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_prov_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = EspressoStore(transport: transport, container: dir)
        let d = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: provider)
        return (d, TokenRefreshObserver(devices: d, store: store, deviceId: info.deviceId))
    }


    func testPV1_theProviderOfTheTokenWinsOverTheConfiguredOne() async throws {
        let transport = ScriptedTransport()
        let (apnsConfigured, _) = try devices(.apns, transport)
        try await apnsConfigured.register(token: fcmToken, provider: .fcm)
        XCTAssertEqual(try transport.body(of: try transport.call("/v1/devices/register", -1))["provider"] as? String, "fcm")

        try await apnsConfigured.register(token: apnsHex)
        XCTAssertEqual(try transport.body(of: try transport.call("/v1/devices/register", -1))["provider"] as? String, "apns", "the configured one")

        let (fcmConfigured, _) = try devices(.fcm, transport)
        try await fcmConfigured.register(token: apnsHex, provider: .apns)
        XCTAssertEqual(try transport.body(of: try transport.call("/v1/devices/register", -1))["provider"] as? String, "apns")
        try await fcmConfigured.register(token: fcmToken)
        XCTAssertEqual(try transport.body(of: try transport.call("/v1/devices/register", -1))["provider"] as? String, "fcm")
    }


    func testPV2_anApnsTokenIsNeverRegisteredAsFcm() async throws {
        let fcmTransport = ScriptedTransport()
        let (_, fcmObserver) = try devices(.fcm, fcmTransport)
        await fcmObserver.onApnsToken(apnsHex)
        XCTAssertEqual(fcmTransport.calls.count, 0, "with Firebase the APNs token belongs to Firebase")

        let apnsTransport = ScriptedTransport()
        let (_, apnsObserver) = try devices(.apns, apnsTransport)
        await apnsObserver.onApnsToken(apnsHex)
        let sent = try apnsTransport.body(of: try apnsTransport.call("/v1/devices/register"))
        XCTAssertEqual(sent["provider"] as? String, "apns")
        XCTAssertEqual(sent["pushToken"] as? String, apnsHex)
    }


    private func start(_ provider: EspressoProvider = .fcm, requireConsent: Bool = false) throws {
        // register answers with the generated fixture body, which `register` decodes.
        let answer = WireStub.Reply.status(200, body: try ContractFixtures.body("register_response.json"))
        WireStub.script("/v1/devices/register", [answer, answer, answer])
        try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_abc123", provider: provider, requireConsent: requireConsent),
            keychainBackend: InMemoryKeychainBackend(), sessionConfiguration: WireStub.sessionConfiguration)
    }

    func testPV3_anFcmTokenIsRegisteredVerbatimAsFcm() async throws {
        try start()
        await EspressoNotify.handlePushToken(fcmToken, provider: .fcm)

        let hit = try XCTUnwrap(WireStub.hits(to: "/v1/devices/register").first)
        let sent = try XCTUnwrap(hit.json)
        XCTAssertEqual(sent["provider"] as? String, "fcm")
        XCTAssertEqual(sent["pushToken"] as? String, fcmToken, "no hex encoding, no change")
        XCTAssertEqual(sent["platform"] as? String, "ios")
        XCTAssertEqual(sent["sdk"] as? String, "ios-native")
        XCTAssertTrue(Set(sent.keys).isSubset(of: Set(fixture.keys)), "unknown keys: \(Set(sent.keys).subtracting(fixture.keys))")

        // The APNs token of the same app is not registered.
        await EspressoNotify.handleDidRegister(deviceToken: Data(repeating: 0xAB, count: 32))
        XCTAssertEqual(WireStub.hits(to: "/v1/devices/register").count, 1)
    }

    func testPV3b_aRotationOfTheFcmTokenKeepsTheUser() async throws {
        try start()
        await EspressoNotify.handlePushToken(fcmToken, provider: .fcm)
        let store = try XCTUnwrap(EspressoNotify.runtime?.store)
        await store.setExternalId("user-1001")
        let rotated = fcmToken.replacingOccurrences(of: "dQw4w9WgXcQ", with: "eRx5x0XhYdR")

        await EspressoNotify.handlePushToken(rotated, provider: .fcm)

        let paths = WireStub.allHits.map(\.path).filter { $0 != "/v1/devices/lifecycle" }
        XCTAssertEqual(paths, ["/v1/devices/register", "/v1/devices/unregister", "/v1/devices/register", "/v1/devices/identify"])
        let second = try XCTUnwrap(WireStub.hits(to: "/v1/devices/register").last?.json)
        XCTAssertEqual(second["provider"] as? String, "fcm")
        XCTAssertEqual(second["pushToken"] as? String, rotated)
        XCTAssertEqual(WireStub.hits(to: "/v1/devices/unregister").first?.json?["pushToken"] as? String, fcmToken)
        XCTAssertEqual(WireStub.hits(to: "/v1/devices/identify").first?.json?["pushToken"] as? String, rotated)
    }

    func testPV3c_anEmptyTokenAndABeforeInitCallAreIgnored() async throws {
        await EspressoNotify.handlePushToken(fcmToken, provider: .fcm)       // not initialized: no crash
        try start()
        await EspressoNotify.handlePushToken("", provider: .fcm)
        XCTAssertEqual(WireStub.allHits.count, 0)
    }


    func testPV4_theHeldTokenKeepsItsProviderUntilConsentIsGiven() async throws {
        try start(.fcm, requireConsent: true)
        await EspressoNotify.handlePushToken(fcmToken, provider: .fcm)
        XCTAssertEqual(WireStub.allHits.count, 0, "no consent, no request")

        await EspressoNotify.setConsentGiven(true)

        let sent = try XCTUnwrap(WireStub.hits(to: "/v1/devices/register").first?.json)
        XCTAssertEqual(sent["provider"] as? String, "fcm")
        XCTAssertEqual(sent["pushToken"] as? String, fcmToken)
    }
}

// feature: registration.register
