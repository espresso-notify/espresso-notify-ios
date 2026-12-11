// APNs token + authorization: XCTest suite.
//
// TDD: this file is written BEFORE the APNsProvider implementation (failing first).
//
// Coverage:
//   - EspressoNotifyPermissionStatus.map: .authorized → .granted
//   - EspressoNotifyPermissionStatus.map: .denied → .denied
//   - EspressoNotifyPermissionStatus.map: .notDetermined → .undetermined
//   - EspressoNotifyPermissionStatus.map: .provisional → .granted (provisional = granted tier)
//   - EspressoNotifyPermissionStatus.map: .ephemeral → .granted
//   - Data.hexEncodedToken: all-zeros → "0000...0000" (32 bytes → 64 hex chars)
//   - Data.hexEncodedToken: known bytes → lowercase hex, no separators
//   - requestPermission: calls requestAuthorization on the mock center
//   - requestPermission: calls registerForRemoteNotifications on the mock application
//   - requestPermission: returns status from getSettings
//   - requestPermission: throws when requestAuthorization throws
//   - handleDidRegister: converts Data → hex, calls devices.register(token:hex) via stub transport
//   - handleDidRegister: registers with provider:apns in the request body
//   - handleDidFailToRegister: calls onError, does NOT throw/crash
//   - getPermissionStatus: reads from mock center's settings
//   - NotificationAuthorizationProviding seam: mock injected without touching real UNUserNotificationCenter
//
// The protocol seam (NotificationAuthorizationProviding / ApplicationRegistering) allows
// these tests to run on the macOS swift test host without UIKit/UNUserNotificationCenter.
//
// Contract:
//   - hex token lowercase, no separators; provider:"apns"; registerForRemoteNotifications on main thread
//   - UNAuthorizationStatus mapping: .authorized/.provisional/.ephemeral → granted; .denied → denied; default → undetermined

import XCTest
import UserNotifications
@testable import EspressoNotify

// MARK: - MockNotificationCenter

/// Captures calls to requestAuthorization and getNotificationSettings.
/// Does NOT use UNUserNotificationCenter directly — runs on macOS test host.
final class MockNotificationCenter: NotificationAuthorizationProviding, @unchecked Sendable {

    // MARK: requestAuthorization
    var requestAuthorizationCalled = false
    var requestAuthorizationOptions: UNAuthorizationOptions = []
    /// Controls what requestAuthorization returns.  Default: (true, nil) → granted.
    var requestAuthorizationResult: (Bool, Error?) = (true, nil)

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        requestAuthorizationCalled = true
        requestAuthorizationOptions = options
        let (granted, error) = requestAuthorizationResult
        if let err = error { throw err }
        return granted
    }

    // Status exposed directly (avoids needing to instantiate UNNotificationSettings in tests)
    var authorizationStatusResult: UNAuthorizationStatus = .authorized
    func authorizationStatus() async -> UNAuthorizationStatus {
        authorizationStatusResult
    }
}

// MARK: - MockApplication

/// Captures calls to registerForRemoteNotifications.
final class MockApplication: ApplicationRegistering, @unchecked Sendable {
    var registerForRemoteNotificationsCalled = false

    func registerForRemoteNotifications() {
        registerForRemoteNotificationsCalled = true
    }
}

// MARK: - Helpers

private func makeRecordingTransport() -> RecordingTransportAPNs {
    RecordingTransportAPNs()
}

/// Simple transport that records the last request sent.
final class RecordingTransportAPNs: EspressoTransporting, @unchecked Sendable {
    struct Recorded {
        let request: EspressoRequest
        let op: String
    }
    private(set) var calls: [Recorded] = []
    var nextStatusCode: Int = 200
    var nextError: Error? = nil
    private let q = DispatchQueue(label: "RecordingTransportAPNs")

    @discardableResult
    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        let rec = Recorded(request: request, op: op)
        q.sync { calls.append(rec) }
        let (status, err) = q.sync { (nextStatusCode, nextError) }
        if let err { throw EspressoNotifyError.transport(err) }
        guard (200..<300).contains(status) else {
            throw EspressoNotifyError.http(status: status, code: nil, retryAfter: nil, path: request.path)
        }
        return status
    }

    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }
}

private func makeDevices(transport: any EspressoTransporting) -> EspressoNotifyDevices {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("espresso_apns_test_\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    let store = EspressoStore(transport: transport, container: tmp)
    let info = DeviceInfo(deviceId: "test-device", appVersion: "1.0", osVersion: "17.0",
                          timezone: "UTC", locale: "en-US")
    return EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)
}

// MARK: - APNsProviderTests

final class APNsProviderTests: XCTestCase {

    // MARK: EspressoNotifyPermissionStatus mapping

    func testMapAuthorizedToGranted() {
        XCTAssertEqual(APNsProvider.mapAuthorizationStatus(.authorized), .granted)
    }

    func testMapDeniedToDenied() {
        XCTAssertEqual(APNsProvider.mapAuthorizationStatus(.denied), .denied)
    }

    func testMapNotDeterminedToUndetermined() {
        XCTAssertEqual(APNsProvider.mapAuthorizationStatus(.notDetermined), .undetermined)
    }

    func testMapProvisionalToGranted() {
        XCTAssertEqual(APNsProvider.mapAuthorizationStatus(.provisional), .granted,
                       "provisional is silent delivery → counts as granted in SDK")
    }

    func testMapEphemeralToGranted() {
        // .ephemeral is iOS-only (App Clips); not available on macOS test host.
        #if !os(macOS)
        XCTAssertEqual(APNsProvider.mapAuthorizationStatus(.ephemeral), .granted,
                       "ephemeral (App Clips) is granted tier")
        #else
        // macOS: skip this assertion — .ephemeral is not a valid value here.
        // The production mapping still handles it via the switch @unknown default → .undetermined.
        // On iOS, .ephemeral maps to .granted (see APNsProvider.mapAuthorizationStatus).
        #endif
    }

    // MARK: Hex encoding

    func testHexEncodingAllZerosProducesLowercaseHex() {
        let data = Data(repeating: 0x00, count: 32)
        let hex = data.espressoHexToken
        XCTAssertEqual(hex, String(repeating: "0", count: 64),
                       "32-byte all-zeros → 64-char lowercase hex string")
    }

    func testHexEncodingKnownBytesProducesCorrectLowercaseHex() {
        // [0x0A, 0xBC, 0xFF] → "0abcff"
        let data = Data([0x0A, 0xBC, 0xFF])
        let hex = data.espressoHexToken
        XCTAssertEqual(hex, "0abcff", "hex must be lowercase with no separators")
    }

    func testHexEncodingNoSeparators() {
        let data = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let hex = data.espressoHexToken
        XCTAssertFalse(hex.contains(" "), "no spaces in hex")
        XCTAssertFalse(hex.contains("-"), "no dashes in hex")
        XCTAssertFalse(hex.contains(":"), "no colons in hex")
        XCTAssertEqual(hex, "deadbeef")
    }

    func testHexEncodingIsLowercase() {
        let data = Data([0xAB, 0xCD, 0xEF])
        let hex = data.espressoHexToken
        XCTAssertEqual(hex, hex.lowercased(), "hex must be all-lowercase")
    }

    // MARK: requestPermission

    func testRequestPermissionCallsRequestAuthorization() async throws {
        let center = MockNotificationCenter()
        center.requestAuthorizationResult = (true, nil)
        center.authorizationStatusResult = .authorized
        let app = MockApplication()

        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)
        let provider = APNsProvider(center: center, application: app, devices: devices, onError: nil)

        _ = try await provider.requestPermission(options: [.alert, .badge, .sound])

        XCTAssertTrue(center.requestAuthorizationCalled,
                      "requestPermission must call requestAuthorization on the center")
        XCTAssertEqual(center.requestAuthorizationOptions, [.alert, .badge, .sound])
    }

    func testRequestPermissionCallsRegisterForRemoteNotificationsAfterGrant() async throws {
        let center = MockNotificationCenter()
        center.requestAuthorizationResult = (true, nil)
        center.authorizationStatusResult = .authorized
        let app = MockApplication()

        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)
        let provider = APNsProvider(center: center, application: app, devices: devices, onError: nil)

        _ = try await provider.requestPermission(options: [.alert, .badge, .sound])

        XCTAssertTrue(app.registerForRemoteNotificationsCalled,
                      "requestPermission must call registerForRemoteNotifications after authorization")
    }

    func testRequestPermissionReturnsGrantedWhenAuthorized() async throws {
        let center = MockNotificationCenter()
        center.requestAuthorizationResult = (true, nil)
        center.authorizationStatusResult = .authorized
        let app = MockApplication()

        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)
        let provider = APNsProvider(center: center, application: app, devices: devices, onError: nil)

        let status = try await provider.requestPermission(options: [.alert, .badge, .sound])
        XCTAssertEqual(status, .granted)
    }

    func testRequestPermissionReturnsDeniedWhenDenied() async throws {
        let center = MockNotificationCenter()
        center.requestAuthorizationResult = (false, nil)
        center.authorizationStatusResult = .denied
        let app = MockApplication()

        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)
        let provider = APNsProvider(center: center, application: app, devices: devices, onError: nil)

        let status = try await provider.requestPermission(options: [.alert, .badge, .sound])
        XCTAssertEqual(status, .denied)
        // registerForRemoteNotifications is called unconditionally regardless of grant
        // outcome so that the system can return a fresh (cached) token on every launch.
        XCTAssertTrue(app.registerForRemoteNotificationsCalled,
                      "registerForRemoteNotifications must be called even when denied")
    }

    func testRequestPermissionThrowsWhenAuthorizationFails() async throws {
        struct AuthError: Error {}
        let center = MockNotificationCenter()
        center.requestAuthorizationResult = (false, AuthError())
        let app = MockApplication()

        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)
        let provider = APNsProvider(center: center, application: app, devices: devices, onError: nil)

        do {
            _ = try await provider.requestPermission(options: [.alert, .badge, .sound])
            XCTFail("requestPermission must throw when requestAuthorization fails")
        } catch is AuthError {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: getPermissionStatus

    func testGetPermissionStatusReturnsUndeterminedWhenNotDetermined() async {
        let center = MockNotificationCenter()
        center.authorizationStatusResult = .notDetermined
        let app = MockApplication()

        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)
        let provider = APNsProvider(center: center, application: app, devices: devices, onError: nil)

        let status = await provider.getPermissionStatus()
        XCTAssertEqual(status, .undetermined)
    }

    func testGetPermissionStatusReturnsDeniedWhenDenied() async {
        let center = MockNotificationCenter()
        center.authorizationStatusResult = .denied
        let app = MockApplication()

        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)
        let provider = APNsProvider(center: center, application: app, devices: devices, onError: nil)

        let status = await provider.getPermissionStatus()
        XCTAssertEqual(status, .denied)
    }

    // MARK: handleDidRegister — token hex conversion + register call

    func testHandleDidRegisterConvertsDataToHexAndRegisters() async throws {
        let center = MockNotificationCenter()
        let app = MockApplication()
        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)
        nonisolated(unsafe) var capturedError: Error? = nil
        let provider = APNsProvider(center: center, application: app, devices: devices,
                                    onError: { capturedError = $0 })

        // Known bytes: [0xDE, 0xAD, 0xBE, 0xEF] → "deadbeef"
        let tokenData = Data([0xDE, 0xAD, 0xBE, 0xEF])
        // handleDidRegister is async and directly awaits devices.register inline —
        // no detached Task; all work is complete by the time the await returns.
        await provider.handleDidRegister(deviceToken: tokenData)

        XCTAssertNil(capturedError, "handleDidRegister must not call onError on success")
        let calls = transport.calls
        XCTAssertEqual(calls.count, 1, "handleDidRegister must call register once")
        let rawBody = try XCTUnwrap(calls[0].request.body, "request body must not be nil")
        var body: [String: Any]?
        XCTAssertNoThrow(
            body = try JSONSerialization.jsonObject(with: rawBody) as? [String: Any],
            "request body must be valid JSON"
        )
        let parsedBody = try XCTUnwrap(body, "request body must deserialize to [String: Any]")
        XCTAssertEqual(parsedBody["pushToken"] as? String, "deadbeef",
                       "token must be hex-encoded lowercase, no separators")
    }

    func testHandleDidRegisterSendsProviderApns() async throws {
        let center = MockNotificationCenter()
        let app = MockApplication()
        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)
        let provider = APNsProvider(center: center, application: app, devices: devices, onError: nil)

        let tokenData = Data([0x01, 0x02, 0x03])
        // handleDidRegister is async and directly awaits devices.register inline —
        // no detached Task; all work is complete by the time the await returns.
        await provider.handleDidRegister(deviceToken: tokenData)

        let calls = transport.calls
        XCTAssertFalse(calls.isEmpty, "handleDidRegister must issue a register request")
        let rawBody = try XCTUnwrap(calls[0].request.body, "request body must not be nil")
        var body: [String: Any]?
        XCTAssertNoThrow(
            body = try JSONSerialization.jsonObject(with: rawBody) as? [String: Any],
            "request body must be valid JSON"
        )
        let parsedBody = try XCTUnwrap(body, "request body must deserialize to [String: Any]")
        XCTAssertEqual(parsedBody["provider"] as? String, "apns",
                       "handleDidRegister must send provider:apns")
    }

    func testHandleDidRegisterPostsToRegisterEndpoint() async {
        let center = MockNotificationCenter()
        let app = MockApplication()
        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)
        let provider = APNsProvider(center: center, application: app, devices: devices, onError: nil)

        // handleDidRegister is async and directly awaits devices.register inline —
        // no detached Task; all work is complete by the time the await returns.
        await provider.handleDidRegister(deviceToken: Data([0xAA, 0xBB]))

        let calls = transport.calls
        XCTAssertFalse(calls.isEmpty)
        XCTAssertEqual(calls[0].request.path, "/v1/devices/register")
        XCTAssertEqual(calls[0].request.method, "POST")
    }

    // MARK: handleDidFailToRegister — never throws, calls onError

    func testHandleDidFailToRegisterCallsOnError() async {
        let center = MockNotificationCenter()
        let app = MockApplication()
        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)

        nonisolated(unsafe) var capturedError: Error? = nil
        let provider = APNsProvider(center: center, application: app, devices: devices,
                                    onError: { capturedError = $0 })

        struct RegistrationError: Error {}
        provider.handleDidFailToRegister(RegistrationError())

        XCTAssertNotNil(capturedError, "handleDidFailToRegister must forward the error to onError")
    }

    func testHandleDidFailToRegisterDoesNotCrash() {
        // Calling without an onError handler must not crash (onError is optional)
        let center = MockNotificationCenter()
        let app = MockApplication()
        let transport = makeRecordingTransport()
        let devices = makeDevices(transport: transport)
        let provider = APNsProvider(center: center, application: app, devices: devices, onError: nil)

        // Must not crash
        struct RegistrationError: Error {}
        provider.handleDidFailToRegister(RegistrationError())
    }

    // MARK: Hex encoding — production-parity regression

    /// Ensure 32-byte APNs token (typical size) produces 64-char string.
    func testHexEncodingFullSizeApnsToken() {
        // 32-byte token (typical APNs production token size)
        let bytes: [UInt8] = (0..<32).map { UInt8($0 % 256) }
        let data = Data(bytes)
        let hex = data.espressoHexToken
        XCTAssertEqual(hex.count, 64, "32-byte token → 64-char hex")
        XCTAssertEqual(hex, hex.lowercased(), "hex must be lowercase")
    }
}

// feature: registration.token-provider
// feature: registration.permission-request

// feature: integration.mode
