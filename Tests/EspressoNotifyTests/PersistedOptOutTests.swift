// The opt-out survives a relaunch and the service extension honours it; with
// consent required and missing the Keychain holds no device id.
//
//   - after disableSDK() and a relaunch nothing is sent, not even the queue of an earlier launch
//   - a push token that arrives while the SDK is off waits for enableSDK()
//   - the device calls refuse with sdkDisabled and send nothing
//   - the extension sends no `received` while the SDK is disabled, and again after enableSDK()
//   - the running SDK: disable, relaunch, still disabled; the opt-out survives an erase
//   - consent missing: no device id (nor anything else) in the Keychain; stored when consent is given

import XCTest
@testable import EspressoNotify

final class PersistedOptOutTests: XCTestCase {

    private let token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"
    private let track = "/v1/notifications/track"

    private func dir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_optout_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private let info = DeviceInfo(deviceId: "device-1", appVersion: "1.0.0", osVersion: "17.0", timezone: "UTC", locale: "en-US")

    private struct Launch {
        let transport: ScriptedTransport
        let store: EspressoStore
        let keychain: KeychainStore
        let observer: TokenRefreshObserver
        let devices: EspressoNotifyDevices
        let consent: ConsentCoordinator
    }

    /// One launch of the app over the same Keychain and container.
    private func launch(_ backend: InMemoryKeychainBackend, container: URL, group: String? = nil) -> Launch {
        let transport = ScriptedTransport()
        let kc = KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, userDefaultsSuiteName: group, backend: backend)
        let store = EspressoStore(transport: transport, container: container, keychainStore: kc)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, keychainStore: kc)
        let observer = TokenRefreshObserver(devices: devices, store: store, deviceId: info.deviceId)
        return Launch(transport: transport, store: store, keychain: kc, observer: observer, devices: devices,
                      consent: ConsentCoordinator(store: store, keychainStore: kc, tokenRefreshObserver: observer))
    }

    private func body(_ event: String, id: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["event": event, "notification_id": id, "push_token": token], options: .sortedKeys)
    }


    func testPO1_afterDisableAndARelaunchNothingIsSent() async throws {
        let backend = InMemoryKeychainBackend()
        let dir = try dir()
        let first = launch(backend, container: dir)
        // An event waits in the queue (the network was down), then the app opts out.
        first.transport.script(track, [.failure(EspressoNotifyError.transport(URLError(.notConnectedToInternet)))])
        await first.store.enqueue(endpoint: track, body: try body("opened", id: 1), triggerFlush: false)
        await first.store.setSDKDisabled(true)

        let second = launch(backend, container: dir)            // the relaunch
        let disabled = await second.store.sdkDisabled
        XCTAssertTrue(disabled, "still disabled")
        let queued = await second.store.queueCount
        XCTAssertEqual(queued, 1, "the old event is still on disk")

        await second.store.enqueue(endpoint: track, body: try body("clicked", id: 2))   // dropped
        await second.store.flush()
        await second.store.flush(.force)
        await second.store.replay()
        XCTAssertEqual(second.transport.calls.count, 0, "nothing is sent")
        let after = await second.store.queueCount
        XCTAssertEqual(after, 1, "and the new event was dropped")

        await second.consent.enableSDK()                         // enableSDK()
        await second.store.flush()
        XCTAssertEqual(second.transport.calls(to: track).count, 1, "the old event goes once the SDK is on")
        let enabledAgain = await launch(backend, container: dir).store.sdkDisabled
        XCTAssertFalse(enabledAgain, "and enableSDK() is remembered too")
    }


    func testPO2_aTokenThatArrivesWhileOffWaitsForEnableSDK() async throws {
        let backend = InMemoryKeychainBackend()
        let l = launch(backend, container: try dir())
        await l.store.setSDKDisabled(true)

        await l.observer.onApnsToken(token)
        XCTAssertEqual(l.transport.calls.count, 0, "no register while off")
        XCTAssertNil(l.keychain.string(forKey: KeychainStore.Keys.pushToken))

        await l.consent.enableSDK()
        XCTAssertEqual(l.transport.calls.map(\.request.path), ["/v1/devices/register"])
        XCTAssertEqual(try l.transport.body(of: try l.transport.call("/v1/devices/register"))["pushToken"] as? String, token)
    }


    func testPO3_theDeviceCallsRefuseWhileOff() async throws {
        let l = launch(InMemoryKeychainBackend(), container: try dir())
        await l.store.setLastToken(token)
        await l.store.setSDKDisabled(true)

        func expectDisabled(_ call: () async throws -> Void, _ name: String) async {
            do { try await call(); XCTFail("\(name) must throw") }
            catch EspressoNotifyError.sdkDisabled { /* expected */ }
            catch { XCTFail("\(name): \(error)") }
        }
        await expectDisabled({ _ = try await l.devices.register(token: self.token) }, "register")
        await expectDisabled({ try await l.devices.identify(externalId: "u") }, "identify")
        await expectDisabled({ try await l.devices.unregister(token: self.token) }, "unregister")
        await expectDisabled({ try await l.devices.updateMetadata(["k": "v"]) }, "updateMetadata")
        XCTAssertEqual(l.transport.calls.count, 0)
    }


    private func suite() -> String {
        let name = "group.test.espresso.optout.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return name
    }

    private final class CountingProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var count = 0
        private static let lock = NSLock()
        static var requests: Int { lock.withLock { count } }
        static func reset() { lock.withLock { count = 0 } }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.lock.withLock { Self.count += 1 }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    func testPO4_theExtensionSendsNoReceivedWhileTheSdkIsDisabled() async throws {
        let group = suite()
        let l = launch(InMemoryKeychainBackend(), container: try dir(), group: group)
        let defaults = UserDefaults(suiteName: group)!
        defaults.set("https://api.espressonotify.com", forKey: "espresso.baseURL")
        defaults.set("pk_test_abc123", forKey: "espresso.projectId")
        let queueFile = try dir().appendingPathComponent(NSEQueue.fileName)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [CountingProtocol.self]
        func report() async {
            await NSEReceivedReporter.report(
                notificationId: 8123, appGroupId: group, session: URLSession(configuration: cfg),
                pushToken: { _ in self.token }, deviceId: { _ in "device-1" }, queueFile: queueFile, signer: { _, _ in nil })
        }

        CountingProtocol.reset()
        XCTAssertTrue(NSEConsent.reportingAllowed(appGroupId: group))
        await l.store.setSDKDisabled(true)                       // disableSDK()
        XCTAssertFalse(NSEConsent.reportingAllowed(appGroupId: group))
        await report()
        XCTAssertEqual(CountingProtocol.requests, 0, "no request")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path), "no queue entry")

        await l.consent.enableSDK()                              // enableSDK()
        XCTAssertTrue(NSEConsent.reportingAllowed(appGroupId: group))
        await report()
        XCTAssertEqual(CountingProtocol.requests, 1)
    }


    func testPO5_theRunningSdkStaysDisabledAcrossLaunchesAndAnEraseKeepsTheOptOut() async throws {
        let backend = InMemoryKeychainBackend()
        let group = suite()
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil }
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123", appGroupId: group),
                                      keychainBackend: backend, sessionConfiguration: WireStub.sessionConfiguration)
        await EspressoNotify.disableSDK()
        EspressoNotify.wipeLocalData()                           // erasing data is not enabling
        EspressoNotify.runtime = nil                             // the app is closed

        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123", appGroupId: group),
                                      keychainBackend: backend, sessionConfiguration: WireStub.sessionConfiguration)
        let store = try XCTUnwrap(EspressoNotify.runtime?.store)
        let disabled = await store.sdkDisabled
        XCTAssertTrue(disabled)
        XCTAssertFalse(NSEConsent.reportingAllowed(appGroupId: group), "and the extension is told at launch")

        await EspressoNotify.enableSDK()
        let enabled = await store.sdkDisabled
        XCTAssertFalse(enabled)
        XCTAssertTrue(NSEConsent.reportingAllowed(appGroupId: group))
    }


    func testPO6_withConsentMissingTheKeychainHoldsNothingAndTheDeviceIdIsStoredWhenConsentIsGiven() async throws {
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil }
        let backend = InMemoryKeychainBackend()
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123", requireConsent: true),
                                      keychainBackend: backend, sessionConfiguration: WireStub.sessionConfiguration)
        let store = try XCTUnwrap(EspressoNotify.runtime?.store)
        let deviceId = await store.deviceId
        XCTAssertNotNil(deviceId, "the SDK still knows a device id (the IDFV)")
        XCTAssertEqual(backend.count, 0, "and the Keychain holds nothing: no device id, no key")
        XCTAssertNil(EspressoNotify.runtime?.keychainStore.string(forKey: KeychainStore.Keys.deviceId))

        await EspressoNotify.setConsentGiven(true)
        XCTAssertEqual(EspressoNotify.runtime?.keychainStore.string(forKey: KeychainStore.Keys.deviceId), deviceId,
                       "the id is stored once consent is given")
    }

    func testPO6b_withoutRequireConsentOrWithConsentKeptTheDeviceIdIsStoredAtOnce() throws {
        for (requireConsent, consentKept) in [(false, false), (true, true)] {
            EspressoNotify.runtime = nil
            let backend = InMemoryKeychainBackend()
            if consentKept {
                KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: backend)
                    .set("1", forKey: KeychainStore.Keys.consentGiven)
            }
            try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123", requireConsent: requireConsent),
                                          keychainBackend: backend, sessionConfiguration: WireStub.sessionConfiguration)
            XCTAssertNotNil(EspressoNotify.runtime?.keychainStore.string(forKey: KeychainStore.Keys.deviceId),
                            "requireConsent \(requireConsent), consent kept \(consentKept)")
        }
        EspressoNotify.runtime = nil
    }

    func testPO6c_deviceInfoWithPersistFalseWritesNothing() {
        let backend = InMemoryKeychainBackend()
        let keychain = DeviceInfoKeychain(service: "com.espressonotify.sdk", accessGroup: nil, backend: backend)
        let id = DeviceInfo.current(overrides: .init(), keychain: keychain, persist: false).deviceId
        XCTAssertFalse(id.isEmpty)
        XCTAssertEqual(backend.count, 0)
        _ = DeviceInfo.current(overrides: .init(deviceId: "given"), keychain: keychain, persist: false)
        XCTAssertEqual(backend.count, 0, "an override is not stored either")
        _ = DeviceInfo.current(overrides: .init(), keychain: keychain)
        XCTAssertEqual(backend.count, 1)
    }
}

// feature: privacy.disable-sdk
