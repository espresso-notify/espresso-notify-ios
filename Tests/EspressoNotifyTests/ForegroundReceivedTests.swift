// iOS `received` for a visible push in the foreground.
//
// feature: tracking.received
//
//  - No extension marker: `willPresent` reports `received` once per id (the iOS 18 double fire reports once).
//  - The extension left its marker: `willPresent` reports nothing.
//  - A silent push never reports `received`.
//  - A push the extension handled (FCM shape, text only) leaves the marker, so the foreground adds nothing.
//  - Without an App Group `initialize` logs `app_group_missing` once; with one it logs nothing.
//  - A push without an Espresso Notify id reports nothing.

import XCTest
import UserNotifications
@testable import EspressoNotify

final class ForegroundReceivedTests: XCTestCase {

    private var group: String!
    private let token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"

    override func setUp() {
        super.setUp()
        group = "group.test.received.\(UUID().uuidString)"
        StubURLProtocol.stubbedStatusCode = 204
        StubURLProtocol.stubbedData = Data()
        StubURLProtocol.stubbedHeaders = [:]
        StubURLProtocol.stubbedError = nil
        StubURLProtocol.lastRequest = nil
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: group)
        super.tearDown()
    }

    private let visible: [AnyHashable: Any] = [
        "aps": ["alert": ["title": "t", "body": "b"]], "notificationId": "8123",
    ]

    private func present(_ delegate: EspressoNotificationDelegate, id: String = "req-1", _ info: [AnyHashable: Any]) {
        delegate.handleWillPresent(requestId: id, userInfo: info, title: "t", body: "b") { _, _ in }
    }

    private func received(_ sink: SpyEventSink) -> [UInt] {
        sink.calls.compactMap { if case .received(let id) = $0.kind { return id } else { return nil } }
    }

    func testNoMarkerReportsOnce() {
        let sink = SpyEventSink()
        let delegate = EspressoNotificationDelegate(eventSink: sink, appGroupId: group)
        present(delegate, visible)
        present(delegate, visible)   // the same request delivered twice
        XCTAssertEqual(received(sink), [8123])
    }

    func testNoAppGroupReportsOnce() {
        let sink = SpyEventSink()
        let delegate = EspressoNotificationDelegate(eventSink: sink)
        present(delegate, id: "req-1", visible)
        present(delegate, id: "req-2", visible)   // the same notification id under another request id
        XCTAssertEqual(received(sink), [8123])
    }

    func testADoubleFiredRequestStaysOnceAfterTheReportedListEvictedItsId() {
        // The request-id guard is the double-fire contract: it outlives the bounded list of reported ids, so the same
        // request delivered again reports nothing even after its id left that list (iOS 18 double fire).
        let sink = SpyEventSink()
        let delegate = EspressoNotificationDelegate(eventSink: sink)
        present(delegate, id: "req-first", visible)
        for n in 1...250 {
            let other: [AnyHashable: Any] = ["aps": ["alert": ["title": "t", "body": "b"]], "notificationId": "\(9000 + n)"]
            present(delegate, id: "req-other-\(n)", other)
        }
        present(delegate, id: "req-first", visible)   // the OS delivers the first request a second time
        XCTAssertEqual(received(sink).filter { $0 == 8123 }, [8123])
    }

    func testAMarkerReportsNothing() {
        ReceivedMarkers.record(8123, appGroupId: group)
        let sink = SpyEventSink()
        present(EspressoNotificationDelegate(eventSink: sink, appGroupId: group), visible)
        XCTAssertEqual(received(sink), [])
        XCTAssertEqual(UserDefaults(suiteName: group)?.stringArray(forKey: ReceivedMarkers.key), ["received:8123"])
    }

    func testAMarkerOfAnotherIdDoesNotHideThisPush() {
        ReceivedMarkers.record(1, appGroupId: group)
        let sink = SpyEventSink()
        present(EspressoNotificationDelegate(eventSink: sink, appGroupId: group), visible)
        XCTAssertEqual(received(sink), [8123])
    }

    func testTheMarkerListIsBounded() {
        for id in 1...(UInt(ReceivedMarkers.limit) + 20) { ReceivedMarkers.record(id, appGroupId: group) }
        XCTAssertEqual(UserDefaults(suiteName: group)?.stringArray(forKey: ReceivedMarkers.key)?.count, ReceivedMarkers.limit)
        XCTAssertFalse(ReceivedMarkers.contains(1, appGroupId: group))
        XCTAssertTrue(ReceivedMarkers.contains(UInt(ReceivedMarkers.limit) + 20, appGroupId: group))
    }

    func testASilentPushNeverReports() {
        let sink = SpyEventSink()
        let delegate = EspressoNotificationDelegate(eventSink: sink, appGroupId: group)
        present(delegate, ["aps": ["content-available": 1], "notificationId": "8123"])
        XCTAssertEqual(received(sink), [])
    }

    func testAPushWithoutAnEspressoIdReportsNothing() {
        let sink = SpyEventSink()
        let delegate = EspressoNotificationDelegate(eventSink: sink, appGroupId: group)
        present(delegate, ["aps": ["alert": ["title": "t"]]])
        XCTAssertEqual(received(sink), [])
    }

    // MARK: - the extension path with the FCM-shaped text push

    /// The payload iOS hands to the extension for an FCM push: `data` at the top level, `aps` with the alert
    /// the system builds from `notification`.
    private func fcmTextUserInfo() throws -> [AnyHashable: Any] {
        let message = try XCTUnwrap(try ContractFixtures.object("fcm_ios_native_text.json")["message"] as? [String: Any])
        var info = try XCTUnwrap(message["data"] as? [String: Any])
        var aps = try XCTUnwrap((message["apns"] as? [String: Any]).flatMap { ($0["payload"] as? [String: Any])?["aps"] as? [String: Any] })
        let notification = try XCTUnwrap(message["notification"] as? [String: Any])
        aps["alert"] = ["title": notification["title"], "body": notification["body"]]
        info["aps"] = aps
        return info
    }

    func testAPushTheExtensionHandledIsNotReportedAgainInTheForeground() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: group))
        defaults.set("https://api.espressonotify.com", forKey: "espresso.baseURL")
        defaults.set("pk_test_abc123", forKey: "espresso.projectId")
        let info = try fcmTextUserInfo()
        let queueFile = FileManager.default.temporaryDirectory.appendingPathComponent("recv_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: queueFile) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        let token = self.token, group = self.group!

        await NSEProcessor.process(content: UNMutableNotificationContent(), userInfo: info, appGroupId: group, session: session) {
            await NSEReceivedReporter.report(
                notificationId: $1, appGroupId: $0, session: session, pushToken: { _ in token },
                deviceId: { _ in "device-1" }, queueFile: queueFile, signer: { _, _ in nil })
        }
        XCTAssertNotNil(StubURLProtocol.lastRequest, "the extension sent received")
        XCTAssertTrue(ReceivedMarkers.contains(8123, appGroupId: group))

        let sink = SpyEventSink()
        present(EspressoNotificationDelegate(eventSink: sink, appGroupId: group), info)
        XCTAssertEqual(received(sink), [])
    }

    func testAFailedExtensionSendStillLeavesTheMarkerAndTheQueueEntry() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: group))
        defaults.set("https://api.espressonotify.com", forKey: "espresso.baseURL")
        defaults.set("pk_test_abc123", forKey: "espresso.projectId")
        StubURLProtocol.stubbedStatusCode = 503
        let queueFile = FileManager.default.temporaryDirectory.appendingPathComponent("recv_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: queueFile) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        await NSEReceivedReporter.report(
            notificationId: 8123, appGroupId: group, session: URLSession(configuration: cfg),
            pushToken: { _ in self.token }, deviceId: { _ in "device-1" }, queueFile: queueFile, signer: { _, _ in nil })
        XCTAssertTrue(ReceivedMarkers.contains(8123, appGroupId: group))
        XCTAssertEqual(NSEQueue.entries(in: queueFile).count, 1, "the app sends it at the next open (no second report now)")
    }

    // MARK: - App Group warning

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var all: [String] { lock.withLock { items } }
    }

    func testInitializeWarnsOnceWithoutAnAppGroup() throws {
        let lines = Lines()
        EspressoLog.sink = { _, text in lines.add(text) }
        AppGroupMissingWarning.reset()
        EspressoNotify.runtime = nil
        defer { EspressoLog.sink = nil; EspressoNotify.runtime = nil; AppGroupMissingWarning.reset() }

        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend())
        EspressoNotify.runtime = nil
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend())

        XCTAssertEqual(lines.all.filter { $0.contains("app_group_missing") }.count, 1)
    }

    func testInitializeWithAnAppGroupDoesNotWarn() throws {
        let lines = Lines()
        EspressoLog.sink = { _, text in lines.add(text) }
        AppGroupMissingWarning.reset()
        EspressoNotify.runtime = nil
        defer { EspressoLog.sink = nil; EspressoNotify.runtime = nil; AppGroupMissingWarning.reset() }

        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123", appGroupId: group), keychainBackend: InMemoryKeychainBackend())

        XCTAssertTrue(lines.all.filter { $0.contains("app_group_missing") }.isEmpty)
    }
}
