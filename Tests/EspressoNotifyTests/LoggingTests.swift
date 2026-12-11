// SDK logging over os.Logger, honoring `logLevel`, and never
// carrying a push token, an external id, a project key or a notification payload.

import XCTest
import OSLog
import UserNotifications
@testable import EspressoNotify

final class LoggingTests: XCTestCase {

    private final class Captured: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(EspressoNotifyLogLevel, String)] = []
        func add(_ level: EspressoNotifyLogLevel, _ text: String) { lock.lock(); items.append((level, text)); lock.unlock() }
        var all: [(EspressoNotifyLogLevel, String)] { lock.lock(); defer { lock.unlock() }; return items }
        var text: String { all.map { $0.1 }.joined(separator: "\n") }
    }

    private var captured: Captured!

    override func setUp() {
        super.setUp()
        captured = Captured()
        let target = captured!
        EspressoLog.sink = { level, text in target.add(level, text) }
        EspressoLog.level = .error
        EspressoNotify.runtime = nil
    }

    override func tearDown() {
        EspressoLog.sink = nil
        EspressoLog.level = .error
        EspressoNotify.runtime = nil
        super.tearDown()
    }

    // MARK: - Level filtering

    private func emitOneOfEach() {
        EspressoLog.error("e")
        EspressoLog.warn("w")
        EspressoLog.info("i")
        EspressoLog.verbose("v")
    }

    func testLevelFilteringEmitsOnlyMessagesAtOrAboveTheConfiguredLevel() {
        let expected: [(EspressoNotifyLogLevel, [String])] = [
            (.none, []),
            (.error, ["e"]),
            (.warn, ["e", "w"]),
            (.info, ["e", "w", "i"]),
            (.verbose, ["e", "w", "i", "v"]),
        ]
        for (level, lines) in expected {
            let target = Captured()
            EspressoLog.sink = { l, t in target.add(l, t) }
            EspressoLog.level = level
            emitOneOfEach()
            XCTAssertEqual(target.all.map { $0.1 }, lines, "logLevel \(level)")
        }
    }

    func testTheConfiguredLogLevelReachesTheLogger() throws {
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123", logLevel: .verbose),
                                      keychainBackend: InMemoryKeychainBackend())
        XCTAssertEqual(EspressoLog.level, .verbose)
        EspressoNotify.runtime = nil
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123", logLevel: .none),
                                      keychainBackend: InMemoryKeychainBackend())
        XCTAssertEqual(EspressoLog.level, .none)
        EspressoLog.error("silenced")
        XCTAssertTrue(captured.all.isEmpty, "logLevel .none must silence the SDK")
    }

    /// With no log level configured the running SDK logs errors and nothing quieter or louder.
    func testADefaultConfigLogsAtErrorLevel() throws {
        EspressoLog.level = .verbose
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend())
        XCTAssertEqual(EspressoLog.level, .error, "the default level is error")
        emitOneOfEach()
        XCTAssertEqual(captured.all.map { $0.1 }, ["e"], "only the error line is written")
    }

    func testNonPublicKeyWarningHonorsLogLevel() throws {
        EspressoLog.level = .warn
        _ = try EspressoTransport.validated(projectId: "live_token_xyz", logLevel: .warn)
        XCTAssertEqual(captured.all.count, 1)
        XCTAssertFalse(captured.text.contains("live_token_xyz"), "the key itself is never logged")
        let quiet = Captured()
        EspressoLog.sink = { l, t in quiet.add(l, t) }
        _ = try EspressoTransport.validated(projectId: "live_token_xyz", logLevel: .error)
        XCTAssertTrue(quiet.all.isEmpty, "logLevel .error must not print the warning")
    }

    // MARK: - os.Logger

    func testMessagesGoThroughOSLoggerUnderTheSDKSubsystem() async throws {
        let marker = "os-logger-marker-\(UUID().uuidString)"
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let start = store.position(date: Date().addingTimeInterval(-1))
        EspressoLog.level = .error
        EspressoLog.error(marker)

        var found = false
        for _ in 0..<20 where !found {
            let entries = try store.getEntries(at: start)
                .compactMap { $0 as? OSLogEntryLog }
                .filter { $0.subsystem == "com.espressonotify.sdk" }
            found = entries.contains { $0.composedMessage.contains(marker) && $0.level == .error }
            if !found { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertTrue(found, "the message must be written with os.Logger, subsystem com.espressonotify.sdk, level error")
    }

    // MARK: - No secrets in the output

    private let token = "TOKEN-SECRET-9f3a7c"
    private let externalId = "user-ext-SECRET-42"
    private let projectKey = "pk_test_SECRETKEY_77"
    private let payloadText = "PAYLOAD-SECRET-order-4411"

    private final class FailingTransport: EspressoTransporting, @unchecked Sendable {
        var status = 500
        func send(_ request: EspressoRequest, op: String) async throws -> Int {
            guard (200..<300).contains(status) else {
                throw EspressoNotifyError.http(status: status, code: nil, retryAfter: nil, path: request.path)
            }
            return status
        }
        func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
            URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
        }
    }

    private struct ThrowingSink: EspressoEventSink {
        struct Boom: Error {}
        func trackOpen(_ notificationId: UInt) throws { throw Boom() }
        func trackDismissed(_ notificationId: UInt) throws { throw Boom() }
        func trackClick(_ notificationId: UInt, action: String) throws { throw Boom() }
        func trackReceived(_ notificationId: UInt) throws { throw Boom() }
        func trackAppOpened() throws { throw Boom() }
        func trackConversion(notificationId: UInt) throws { throw Boom() }
    }

    func testNoTokenExternalIdKeyOrPayloadReachesTheLog() async throws {
        EspressoLog.level = .verbose
        let container = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_log_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let ok = FailingTransport(); ok.status = 200
        let failing = FailingTransport()

        let info = DeviceInfo(deviceId: "device-SECRET-id", appVersion: "1.0", osVersion: "17.0",
                              timezone: "UTC", locale: "en-US")
        let keychain = KeychainStore(service: "log-test-\(UUID().uuidString)", accessGroup: nil,
                                     backend: InMemoryKeychainBackend())

        // Successful register and identify (info lines), with the secret token and external id.
        let store = EspressoStore(transport: ok, container: container)
        let devices = EspressoNotifyDevices(transport: ok, store: store, deviceInfo: info,
                                            provider: .apns, keychainStore: keychain)
        _ = try await devices.register(token: token)
        try await devices.identify(externalId: externalId)

        // Queue an event whose body carries the secrets; a 400 drops it (warn line).
        let dropping = FailingTransport(); dropping.status = 400
        let dropStore = EspressoStore(transport: dropping, container: container.appendingPathComponent("drop"))
        let body = try JSONSerialization.data(withJSONObject:
            ["push_token": token, "external_id": externalId, "payload": payloadText, "project": projectKey])
        await dropStore.enqueue(endpoint: "/v1/notifications/track", body: body)
        await dropStore.flush()

        // A failing token registration (error line).
        let failStore = EspressoStore(transport: failing, container: container.appendingPathComponent("fail"))
        let failDevices = EspressoNotifyDevices(transport: failing, store: failStore, deviceInfo: info, provider: .apns)
        let observer = TokenRefreshObserver(devices: failDevices, store: failStore, deviceId: info.deviceId)
        await observer.onApnsToken(token)

        // A throwing event sink while handling a tap whose payload carries secrets (error line).
        let delegate = EspressoNotificationDelegate(eventSink: ThrowingSink())
        let done = expectation(description: "completion")
        delegate.handleNotificationResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["notification_id": 7, "body": payloadText, "token": token, "external_id": externalId],
            completionHandler: { done.fulfill() })
        await fulfillment(of: [done], timeout: 2)

        let output = captured.text
        XCTAssertGreaterThanOrEqual(captured.all.count, 5, "the flows must actually log; got:\n\(output)")
        for secret in [token, externalId, projectKey, payloadText, "device-SECRET-id"] {
            XCTAssertFalse(output.contains(secret), "log output must not contain \(secret):\n\(output)")
        }
        XCTAssertTrue(captured.all.contains { $0.0 == .info && $0.1.contains("device registered") })
        XCTAssertTrue(captured.all.contains { $0.0 == .warn && $0.1.contains("HTTP 400") })
        XCTAssertTrue(captured.all.contains { $0.0 == .error })
    }
}

// feature: platform.log-level
