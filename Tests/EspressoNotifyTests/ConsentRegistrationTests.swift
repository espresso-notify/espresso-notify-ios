// Consent and registration: the device registers once consent is given, and the extension
// flags and sends nothing while consent is missing.
//
//   WHEN setConsentGiven(true) is called after requireConsent: true blocked registration,
//        the SDK registers the device within the same session (no call from the app).
//   WHILE consent is not given the SDK sends no request and keeps nothing but the consent
//        flag; the service extension sends no `received` and writes no queue entry.
//
// The register body is checked against the generated contract fixture register_request.json
// (keys) and the `sdk` marker; the extension report is driven through `NSEReceivedReporter`, the
// code the extension target calls.

import XCTest
@testable import EspressoNotify

// MARK: - A URLProtocol that counts what the extension sends

private final class CountingURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var status = 204
    private static let lock = NSLock()

    static func reset(status: Int = 204) { lock.withLock { requests = []; self.status = status } }
    static var count: Int { lock.withLock { requests.count } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.requests.append(request) }
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.lock.withLock { Self.status },
                                       httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ConsentRegistrationTests: XCTestCase {

    private let token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"
    private let info = DeviceInfo(deviceId: "device-1", appVersion: "1.0.0", osVersion: "17.0",
                                  timezone: "America/Sao_Paulo", locale: "pt-BR")

    private func container() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_consent_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private struct Rig {
        let transport: DecodingTransport
        let store: EspressoStore
        let keychain: KeychainStore
        let backend: InMemoryKeychainBackend
        let observer: TokenRefreshObserver
        let consent: ConsentCoordinator
    }

    private func makeRig(requireConsent: Bool = true, suite: String? = nil) throws -> Rig {
        let transport = DecodingTransport()
        let backend = InMemoryKeychainBackend()
        let kc = KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil,
                               userDefaultsSuiteName: suite, backend: backend)
        let store = EspressoStore(transport: transport, container: try container(),
                                  requireConsent: requireConsent, keychainStore: kc)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info,
                                            keychainStore: kc)
        let observer = TokenRefreshObserver(devices: devices, store: store, deviceId: info.deviceId)
        return Rig(transport: transport, store: store, keychain: kc, backend: backend, observer: observer,
                   consent: ConsentCoordinator(store: store, keychainStore: kc, tokenRefreshObserver: observer))
    }

    private func body(_ call: DecodingTransport.Recorded) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(call.request.body)) as? [String: Any])
    }

    // MARK: - the device registers when consent is given

    func testTheTokenWaitsForConsentThenRegistersInTheSameSession() async throws {
        let rig = try makeRig()

        await rig.observer.onApnsToken(token)

        XCTAssertEqual(rig.transport.calls.count, 0, "no request while consent is missing")
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.pushToken), "the token is not stored")
        let lastToken = await rig.store.lastToken
        XCTAssertNil(lastToken)

        await rig.consent.setConsentGiven(true)

        XCTAssertEqual(rig.transport.calls.map(\.request.path), ["/v1/devices/register"])
        let sent = try body(try XCTUnwrap(rig.transport.calls.first))
        XCTAssertEqual(sent["pushToken"] as? String, token)
        XCTAssertEqual(sent["platform"] as? String, "ios")
        XCTAssertEqual(sent["sdk"] as? String, "ios-native")
        XCTAssertEqual(sent["device_id"] as? String, "device-1")
        let accepted = Set(try ContractFixtures.object("register_request.json").keys)
        XCTAssertTrue(Set(sent.keys).isSubset(of: accepted), "unknown keys: \(Set(sent.keys).subtracting(accepted))")
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.pushToken), token)
        let registered = await rig.store.lastToken
        XCTAssertEqual(registered, token)
    }

    func testGrantingConsentWithNoTokenSendsNothing() async throws {
        let rig = try makeRig()
        await rig.consent.setConsentGiven(true)
        XCTAssertEqual(rig.transport.calls.count, 0)
    }

    func testRevokingConsentRegistersNothing() async throws {
        let rig = try makeRig()
        await rig.observer.onApnsToken(token)
        await rig.consent.setConsentGiven(false)
        XCTAssertEqual(rig.transport.calls.count, 0)
    }

    func testTheNewestTokenIsTheOneRegisteredAndOnlyOnce() async throws {
        let rig = try makeRig()
        let newer = "ffff" + token.dropFirst(4)
        await rig.observer.onApnsToken(token)
        await rig.observer.onApnsToken(newer)

        await rig.consent.setConsentGiven(true)
        await rig.consent.setConsentGiven(true)

        XCTAssertEqual(rig.transport.calls.map(\.request.path), ["/v1/devices/register"])
        XCTAssertEqual(try body(try XCTUnwrap(rig.transport.calls.first))["pushToken"] as? String, newer)
    }

    func testWithoutRequireConsentTheTokenRegistersAtOnce() async throws {
        let rig = try makeRig(requireConsent: false)
        await rig.observer.onApnsToken(token)
        XCTAssertEqual(rig.transport.calls.map(\.request.path), ["/v1/devices/register"])
    }

    // MARK: - the consent flag the extension reads

    private func suite() -> String {
        let name = "group.test.espresso.consent.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return name
    }

    func testTheExtensionMayReportOnlyWhenConsentIsNotRequiredOrGiven() {
        XCTAssertTrue(NSEConsent.allows(requireConsent: false, consentGiven: false))
        XCTAssertTrue(NSEConsent.allows(requireConsent: false, consentGiven: true))
        XCTAssertFalse(NSEConsent.allows(requireConsent: true, consentGiven: false))
        XCTAssertTrue(NSEConsent.allows(requireConsent: true, consentGiven: true))
    }

    func testGrantingConsentOpensTheExtensionFlagAndRevokingClosesIt() async throws {
        let group = suite()
        let rig = try makeRig(suite: group)
        rig.keychain.setBool(true, forFlag: KeychainStore.Flags.requireConsent)
        XCTAssertFalse(NSEConsent.reportingAllowed(appGroupId: group))

        await rig.consent.setConsentGiven(true)
        XCTAssertTrue(NSEConsent.reportingAllowed(appGroupId: group))

        await rig.consent.setConsentGiven(false)
        XCTAssertFalse(NSEConsent.reportingAllowed(appGroupId: group))
    }

    func testInitializeLeavesTheExtensionTheConsentFlags() async throws {
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil }
        let group = suite()
        try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_abc123", requireConsent: true, appGroupId: group),
            keychainBackend: InMemoryKeychainBackend())
        XCTAssertFalse(NSEConsent.reportingAllowed(appGroupId: group), "required and not given")

        await EspressoNotify.setConsentGiven(true)
        XCTAssertTrue(NSEConsent.reportingAllowed(appGroupId: group), "the facade reaches the flag")
    }

    func testAnAppThatDoesNotRequireConsentLeavesTheExtensionOpen() throws {
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil }
        let group = suite()
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123", appGroupId: group),
                                      keychainBackend: InMemoryKeychainBackend())
        XCTAssertTrue(NSEConsent.reportingAllowed(appGroupId: group))
    }

    // MARK: - the extension sends no `received` and writes no queue entry

    private func reportReceived(group: String, queueFile: URL, token: String? = nil) async {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [CountingURLProtocol.self]
        await NSEReceivedReporter.report(
            notificationId: 8123, appGroupId: group, session: URLSession(configuration: cfg),
            pushToken: { _ in token ?? self.token }, deviceId: { _ in "device-1" },
            queueFile: queueFile, signer: { _, _ in nil })
    }

    private func prepareGroup(requireConsent: Bool, consentGiven: Bool) -> String {
        let group = suite()
        let defaults = UserDefaults(suiteName: group)!
        defaults.set("https://api.espressonotify.com", forKey: "espresso.baseURL")
        defaults.set("pk_test_abc123", forKey: "espresso.projectId")
        defaults.set(requireConsent, forKey: KeychainStore.Flags.requireConsent)
        defaults.set(consentGiven, forKey: KeychainStore.Flags.consentGiven)
        return group
    }

    func testTheExtensionSendsNoReceivedAndWritesNoEntryWithoutConsent() async throws {
        CountingURLProtocol.reset()
        let queueFile = try container().appendingPathComponent(NSEQueue.fileName)
        let group = prepareGroup(requireConsent: true, consentGiven: false)

        await reportReceived(group: group, queueFile: queueFile)

        XCTAssertEqual(CountingURLProtocol.count, 0, "no request")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path), "no queue entry")
    }

    func testTheExtensionReportsReceivedOnceConsentIsGiven() async throws {
        CountingURLProtocol.reset()
        let queueFile = try container().appendingPathComponent(NSEQueue.fileName)
        let group = prepareGroup(requireConsent: true, consentGiven: true)

        await reportReceived(group: group, queueFile: queueFile)

        XCTAssertEqual(CountingURLProtocol.count, 1)
        let sent = try XCTUnwrap(CountingURLProtocol.requests.first)
        XCTAssertEqual(sent.url?.path, "/v1/notifications/track")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(sent.httpBody ?? sent.bodyStreamData())) as? [String: Any])
        XCTAssertEqual(payload["event"] as? String, "received")
        XCTAssertEqual(payload["notification_id"] as? Int, 8123)
        XCTAssertEqual(payload["push_token"] as? String, token)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path), "delivered, so removed from the file")
    }

    func testTheExtensionReportsWhenTheAppDoesNotRequireConsent() async throws {
        CountingURLProtocol.reset()
        let queueFile = try container().appendingPathComponent(NSEQueue.fileName)
        let group = prepareGroup(requireConsent: false, consentGiven: false)
        await reportReceived(group: group, queueFile: queueFile)
        XCTAssertEqual(CountingURLProtocol.count, 1)
    }

    func testAFailedSendLeavesTheEntryForTheApp() async throws {
        CountingURLProtocol.reset(status: 503)
        let queueFile = try container().appendingPathComponent(NSEQueue.fileName)
        let group = prepareGroup(requireConsent: true, consentGiven: true)

        await reportReceived(group: group, queueFile: queueFile)

        XCTAssertEqual(NSEQueue.entries(in: queueFile).count, 1)
    }

    func testTheExtensionNeverReportsWithAnEmptyToken() async throws {
        CountingURLProtocol.reset()
        let queueFile = try container().appendingPathComponent(NSEQueue.fileName)
        let group = prepareGroup(requireConsent: false, consentGiven: false)

        await reportReceived(group: group, queueFile: queueFile, token: "")

        XCTAssertEqual(CountingURLProtocol.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path))
    }
}

private extension URLRequest {
    /// URLProtocol receives the body as a stream.
    func bodyStreamData() -> Data? {
        guard let stream = httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let n = stream.read(buffer, maxLength: 4096)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

// feature: privacy.consent
