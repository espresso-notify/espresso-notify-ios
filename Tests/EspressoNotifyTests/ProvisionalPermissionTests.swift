// `EspressoNotify.requestProvisionalPermission()`: provisional authorization is asked with the
// `.provisional` option, a provisional grant is a grant, the app is registered for remote notifications so the
// token reaches `register`, and the change of permission reaches `/v1/devices/lifecycle` even though no
// prompt (and so no new activation) follows.

import XCTest
import UserNotifications
@testable import EspressoNotify

/// The system's notification center: the status is `before` until it is asked, `after` from then on.
private final class ProvisionalCenter: NotificationAuthorizationProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var status: UNAuthorizationStatus
    private let after: UNAuthorizationStatus
    private let failure: Error?
    private var asked: [UNAuthorizationOptions] = []

    init(before: UNAuthorizationStatus, after: UNAuthorizationStatus, failure: Error? = nil) {
        self.status = before
        self.after = after
        self.failure = failure
    }

    var requests: [UNAuthorizationOptions] { lock.withLock { asked } }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        lock.withLock { asked.append(options) }
        if let failure { throw failure }
        lock.withLock { status = after }
        return after != .denied
    }

    func authorizationStatus() async -> UNAuthorizationStatus { lock.withLock { status } }
}

final class ProvisionalPermissionTests: XCTestCase {

    private let register = "/v1/devices/register"
    private let lifecycle = "/v1/devices/lifecycle"
    private let tokenData = Data([0xDE, 0xAD, 0xBE, 0xEF, 0xDE, 0xAD, 0xBE, 0xEF,
                                  0xDE, 0xAD, 0xBE, 0xEF, 0xDE, 0xAD, 0xBE, 0xEF,
                                  0xDE, 0xAD, 0xBE, 0xEF, 0xDE, 0xAD, 0xBE, 0xEF,
                                  0xDE, 0xAD, 0xBE, 0xEF, 0xDE, 0xAD, 0xBE, 0xEF])

    private struct Rig {
        let provider: APNsProvider
        let center: ProvisionalCenter
        let application: MockApplication
        let tracker: AutoTracker
        let store: EspressoStore
        let transport: ScriptedTransport
        let keychain: KeychainStore
    }

    private func makeRig(before: UNAuthorizationStatus = .notDetermined, after: UNAuthorizationStatus = .provisional,
                         failure: Error? = nil, requireConsent: Bool = false) throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_provisional_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let keychain = KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: InMemoryKeychainBackend())
        let transport = ScriptedTransport()
        let store = EspressoStore(transport: transport, container: dir, requireConsent: requireConsent, keychainStore: keychain)
        let info = DeviceInfo(deviceId: "test-device", appVersion: "1.0", osVersion: "17.0",
                              timezone: "UTC", locale: "en-US")
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)
        let observer = TokenRefreshObserver(devices: devices, store: store, deviceId: info.deviceId, onError: nil)
        let center = ProvisionalCenter(before: before, after: after, failure: failure)
        let application = MockApplication()
        let provider = APNsProvider(center: center, application: application, devices: devices, onError: nil,
                                    tokenRefreshObserver: observer)
        let tracker = AutoTracker(
            center: NotificationCenter(), eventTracker: EventTracker(store: store),
            lifecycleTracker: LifecycleTracker(store: store), store: store, keychain: keychain,
            permission: { await provider.getPermissionStatus() }, isActive: { false })
        return Rig(provider: provider, center: center, application: application, tracker: tracker, store: store,
                   transport: transport, keychain: keychain)
    }

    private func ask(_ rig: Rig, autoTrack: Bool = true) async throws -> EspressoNotifyPermissionStatus {
        try await EspressoNotify.requestProvisionalPermission(provider: rig.provider,
                                                              autoTracker: autoTrack ? rig.tracker : nil)
    }

    private func settle(_ rig: Rig, lifecycles: Int = 0) async throws {
        for _ in 0..<300 {
            if rig.transport.calls(to: lifecycle).count >= lifecycles { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await rig.store.flush()
        try await Task.sleep(nanoseconds: 80_000_000)      // time for a wrongful extra event to show
    }

    // feature: registration.provisional-permission
    func testItAsksWithTheProvisionalOptionAndAProvisionalGrantIsGranted() async throws {
        let rig = try makeRig()

        let status = try await ask(rig)

        XCTAssertEqual(status, .granted)
        XCTAssertEqual(rig.center.requests, [[.alert, .badge, .sound, .provisional]])
        XCTAssertTrue(rig.application.registerForRemoteNotificationsCalled, "the token is asked for")
    }

    // feature: registration.provisional-permission
    func testTheTokenThatFollowsRegistersAndTheChangeIsReportedToLifecycle() async throws {
        let rig = try makeRig()

        _ = try await ask(rig)
        // No token yet: the lifecycle event waits for it instead of going out empty.
        let waiting = await rig.store.awaitingTokenCount
        XCTAssertEqual(waiting, 1)
        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 0)

        await rig.provider.handleDidRegister(deviceToken: tokenData)
        try await settle(rig, lifecycles: 1)

        let token = tokenData.espressoHexToken
        let registered = try rig.transport.body(of: rig.transport.call(register))
        XCTAssertEqual(registered["pushToken"] as? String, token)
        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 1)
        let sent = try rig.transport.body(of: rig.transport.call(lifecycle))
        XCTAssertEqual(sent["kind"] as? String, "permission")
        XCTAssertEqual(sent["from"] as? String, "undetermined")
        XCTAssertEqual(sent["to"] as? String, "granted")
        XCTAssertEqual(sent["push_token"] as? String, token)
    }

    // feature: registration.provisional-permission
    func testTheNextActivationDoesNotReportTheSameChangeAgain() async throws {
        let rig = try makeRig()
        await rig.store.setLastToken("a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90")

        _ = try await ask(rig)
        try await settle(rig, lifecycles: 1)
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.permissionStatus), "granted")

        await rig.tracker.becameActive()
        _ = try await ask(rig)                              // asking again changes nothing
        try await settle(rig, lifecycles: 1)

        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 1)
    }

    // feature: registration.provisional-permission
    func testTheStatusTheSDKLastSawIsTheOneTheChangeStartsFrom() async throws {
        let rig = try makeRig(before: .notDetermined)
        await rig.store.setLastToken("a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90")
        rig.keychain.set("denied", forKey: KeychainStore.Keys.permissionStatus)

        _ = try await ask(rig)
        try await settle(rig, lifecycles: 1)

        let sent = try rig.transport.body(of: rig.transport.call(lifecycle))
        XCTAssertEqual(sent["from"] as? String, "denied")
        XCTAssertEqual(sent["to"] as? String, "granted")
    }

    // feature: registration.provisional-permission
    func testAUserWhoRefusedStaysDeniedAndNothingIsReported() async throws {
        let rig = try makeRig(before: .denied, after: .denied)
        await rig.store.setLastToken("a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90")

        let status = try await ask(rig)
        try await settle(rig)

        XCTAssertEqual(status, .denied)
        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 0)
    }

    // feature: registration.provisional-permission
    func testWithoutConsentTheSystemIsAskedButNothingIsReportedOrKept() async throws {
        let rig = try makeRig(requireConsent: true)
        await rig.store.setLastToken("a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90")

        let status = try await ask(rig)
        try await settle(rig)

        XCTAssertEqual(status, .granted)
        XCTAssertEqual(rig.center.requests.count, 1)
        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 0)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.permissionStatus))
    }

    // feature: registration.provisional-permission
    func testADisabledSDKReportsAndKeepsNothing() async throws {
        let rig = try makeRig()
        await rig.store.setLastToken("a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90")
        await rig.store.setSDKDisabled(true)

        _ = try await ask(rig)
        try await settle(rig)

        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 0)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.permissionStatus))
    }

    // feature: registration.provisional-permission
    func testWithAutoTrackOffTheAppReportsTheChangeItself() async throws {
        let rig = try makeRig()
        await rig.store.setLastToken("a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90")

        let status = try await ask(rig, autoTrack: false)
        try await settle(rig)

        XCTAssertEqual(status, .granted)
        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 0)
    }

    // feature: registration.provisional-permission
    func testAFailureOfTheSystemIsThrownAndNothingIsReported() async throws {
        let rig = try makeRig(failure: URLError(.unknown))
        await rig.store.setLastToken("a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90")

        do {
            _ = try await ask(rig)
            XCTFail("the error of the system reaches the app")
        } catch {
            XCTAssertTrue(error is URLError)
        }
        try await settle(rig)

        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 0)
        XCTAssertFalse(rig.application.registerForRemoteNotificationsCalled)
    }

    // feature: registration.provisional-permission
    func testThePublicCallNeedsInitializeAndThenAnswers() async throws {
        await EspressoNotify.destroy()
        do {
            try await EspressoNotify.requestProvisionalPermission()
            XCTFail("nothing to ask before initialize")
        } catch EspressoNotifyError.notInitialized {
            // expected
        }

        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"),
                                      keychainBackend: InMemoryKeychainBackend())
        let status = try await EspressoNotify.requestProvisionalPermission()
        // The macOS test host has no notification center: the stub answers "never asked".
        XCTAssertEqual(status, .undetermined)
        await EspressoNotify.destroy()
    }
}
