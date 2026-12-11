// The SDK marker for an SDK that wraps this one: the Flutter plugin names itself in
// `EspressoConfig.wrapperSdk` and the registration carries `sdk: flutter` instead of `ios-native`.
//
//   - without a wrapper the registration carries ios-native
//   - with wrapperSdk "flutter" every registration carries flutter, and its keys stay inside the contract fixture
//   - a wrapper this SDK does not know keeps ios-native and logs one warning at startup
//   - a token that rotates is registered again with the same marker

import XCTest
@testable import EspressoNotify

final class WrapperMarkerTests: XCTestCase {

    private let registerPath = "/v1/devices/register"
    private var fixture: [String: Any] = [:]
    private var fcmToken: String { fixture["pushToken"] as! String }

    override func setUpWithError() throws {
        try super.setUpWithError()
        fixture = try ContractFixtures.object("register_request.json")
        WireStub.reset()
        EspressoNotify.runtime = nil
    }

    override func tearDown() {
        EspressoNotify.runtime = nil
        EspressoLog.sink = nil
        EspressoLog.level = .error
        WireStub.reset()
        super.tearDown()
    }

    private func start(wrapper: String?, logLevel: EspressoNotifyLogLevel = .error) throws {
        let ok = try WireStub.Reply.status(200, body: ContractFixtures.body("register_response.json"))
        WireStub.script(registerPath, [ok, ok, ok])
        try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_abc123", provider: .fcm, logLevel: logLevel, wrapperSdk: wrapper),
            keychainBackend: InMemoryKeychainBackend(), sessionConfiguration: WireStub.sessionConfiguration)
    }

    private func sentMarkers() -> [String?] {
        WireStub.hits(to: registerPath).map { $0.json?["sdk"] as? String }
    }

    func testWM1_withoutAWrapperTheRegistrationCarriesIosNative() async throws {
        try start(wrapper: nil)
        await EspressoNotify.handlePushToken(fcmToken, provider: .fcm)
        XCTAssertEqual(sentMarkers(), ["ios-native"])
    }

    func testWM2_aFlutterWrapperRegistersAsFlutter() async throws {
        try start(wrapper: "flutter")
        await EspressoNotify.handlePushToken(fcmToken, provider: .fcm)

        let sent = try XCTUnwrap(WireStub.hits(to: registerPath).first?.json)
        XCTAssertEqual(sent["sdk"] as? String, "flutter")
        XCTAssertEqual(sent["platform"] as? String, "ios")
        XCTAssertTrue(Set(sent.keys).isSubset(of: Set(fixture.keys)), "unknown keys: \(Set(sent.keys).subtracting(fixture.keys))")
    }

    func testWM3_anUnknownWrapperKeepsIosNativeAndLogsOneWarning() async throws {
        let lines = LockedValue<[String]>([])
        EspressoLog.sink = { level, text in if level == .warn { lines.withLock { $0.append(text) } } }
        try start(wrapper: "capacitor", logLevel: .warn)
        await EspressoNotify.handlePushToken(fcmToken, provider: .fcm)

        XCTAssertEqual(sentMarkers(), ["ios-native"], "the server would refuse an unknown marker with 400 invalid_sdk")
        XCTAssertEqual(lines.withLock { $0.count }, 1)
    }

    func testWM4_aRotatedTokenIsRegisteredWithTheSameMarker() async throws {
        try start(wrapper: "flutter")
        await EspressoNotify.handlePushToken(fcmToken, provider: .fcm)
        await EspressoNotify.handlePushToken(fcmToken + "-rotated", provider: .fcm)

        XCTAssertEqual(sentMarkers(), ["flutter", "flutter"])
    }
}

// feature: registration.sdk-marker
