// Three edge cases:
//   1. a push token that is the empty string is no token: events wait, none is built with it;
//   2. the Notification Service Extension without an App Group still shows the push and logs ONE
//      warning (edge case);
//   3. the answer to a request whose clock is off is a typed error.

import XCTest
import UserNotifications
@testable import EspressoNotify

private final class FailingTransport: EspressoTransporting, @unchecked Sendable {
    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        throw EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: request.path)
    }
    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
}

final class EdgeCaseTests: XCTestCase {

    override func setUp() {
        super.setUp()
        StubURLProtocol.stubbedStatusCode = 200
        StubURLProtocol.stubbedData = Data()
        StubURLProtocol.stubbedHeaders = [:]
        StubURLProtocol.stubbedError = nil
        StubURLProtocol.lastRequest = nil
        NSEProcessor.resetWarning()
    }

    override func tearDown() {
        EspressoLog.sink = nil
        EspressoLog.level = .error
        NSEProcessor.resetWarning()
        StubURLProtocol.stubbedStatusCode = 200
        StubURLProtocol.stubbedData = Data()
        StubURLProtocol.stubbedHeaders = [:]
        StubURLProtocol.lastRequest = nil
        super.tearDown()
    }

    // MARK: - 1. An empty push token is no token

    private func makeStore() throws -> EspressoStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("EdgeCaseTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return EspressoStore(transport: FailingTransport(), container: dir, onError: nil)
    }

    func testAnEventWaitsWhenTheStoredTokenIsEmpty() async throws {
        let store = try makeStore()
        await store.setLastToken("")
        let built = Seen()

        await store.enqueueWhenTokenKnown(endpoint: "/v1/notifications/track") { token in
            built.add(token)
            return Data("{}".utf8)
        }

        let queued = await store.queueCount
        let waiting = await store.awaitingTokenCount
        XCTAssertEqual(queued, 0, "an empty token must not queue an event")
        XCTAssertEqual(waiting, 1, "the event waits for a real token")
        XCTAssertEqual(built.all, [], "no body is ever built with an empty token")
    }

    func testSettingAnEmptyTokenDoesNotReleaseTheWaitingEvents() async throws {
        let store = try makeStore()
        let built = Seen()
        await store.enqueueWhenTokenKnown(endpoint: "/v1/notifications/track") { token in
            built.add(token)
            return Data("{}".utf8)
        }
        let before = await store.awaitingTokenCount
        XCTAssertEqual(before, 1)

        await store.setLastToken("")

        let waiting = await store.awaitingTokenCount
        let queued = await store.queueCount
        XCTAssertEqual(waiting, 1, "an empty token releases nothing")
        XCTAssertEqual(queued, 0)
        XCTAssertEqual(built.all, [])

        await store.setLastToken("tok-real")
        let after = await store.awaitingTokenCount
        XCTAssertEqual(after, 0, "a real token releases the event")
        XCTAssertEqual(built.all, ["tok-real"])
    }

    // MARK: - 2. The extension without an App Group

    private static let tinyPNG = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!

    private func session() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func capturedWarnings() -> Seen {
        let warnings = Seen()
        EspressoLog.sink = { level, text in if level == .warn { warnings.add(text) } }
        return warnings
    }

    private func imagePush() throws -> (UNMutableNotificationContent, [AnyHashable: Any]) {
        let info = try ContractFixtures.object("apns_image.json")
        let content = UNMutableNotificationContent()
        content.userInfo = info
        content.threadIdentifier = "offers-thread"
        StubURLProtocol.stubbedData = Self.tinyPNG
        StubURLProtocol.stubbedHeaders = ["Content-Type": "image/png"]
        return (content, info)
    }

    func testWithoutAnAppGroupThePushIsStillShownAndOneWarningIsLogged() async throws {
        let warnings = capturedWarnings()
        let (content, info) = try imagePush()
        let reported = Seen()

        await NSEProcessor.process(content: content, userInfo: info, appGroupId: nil, session: session()) { group, id in
            reported.add("\(group)/\(id)")
        }

        XCTAssertEqual(content.threadIdentifier, "offers-thread", "the thread is kept")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, "https://cdn.example.test/offers/spring.png",
                       "the image is still downloaded")
        XCTAssertEqual(content.attachments.count, 1, "the image is still attached")
        XCTAssertEqual(reported.all, [], "nothing can be reported without the group")
        XCTAssertEqual(warnings.all.count, 1, "exactly one warning")
        XCTAssertTrue(warnings.all.first?.contains("App Group") == true)
        XCTAssertTrue(warnings.all.first?.contains(NSEProcessor.appGroupInfoKey) == true, "the warning names the key to add")
    }

    func testTheWarningIsWrittenOncePerProcess() async throws {
        let warnings = capturedWarnings()
        for _ in 0..<3 {
            let (content, info) = try imagePush()
            await NSEProcessor.process(content: content, userInfo: info, appGroupId: nil, session: session()) { _, _ in }
        }
        XCTAssertEqual(warnings.all.count, 1, "three pushes, one warning")

        NSEProcessor.resetWarning()
        let (content, info) = try imagePush()
        await NSEProcessor.process(content: content, userInfo: info, appGroupId: nil, session: session()) { _, _ in }
        XCTAssertEqual(warnings.all.count, 2, "a new process warns again")
    }

    func testWithAnAppGroupThePushIsReportedAndNothingIsLogged() async throws {
        let warnings = capturedWarnings()
        let (content, info) = try imagePush()
        let reported = Seen()

        await NSEProcessor.process(content: content, userInfo: info, appGroupId: "group.example.app", session: session()) { group, id in
            reported.add("\(group)/\(id)")
        }

        XCTAssertEqual(reported.all, ["group.example.app/8123"])
        XCTAssertEqual(content.attachments.count, 1)
        XCTAssertEqual(warnings.all, [])
    }

    func testAPushWithoutANotificationIdLogsNoWarningAndReportsNothing() async throws {
        let warnings = capturedWarnings()
        let content = UNMutableNotificationContent()
        let reported = Seen()

        await NSEProcessor.process(content: content, userInfo: ["screen": "offers"], appGroupId: nil, session: session()) { group, id in
            reported.add("\(group)/\(id)")
        }

        XCTAssertEqual(reported.all, [])
        XCTAssertEqual(warnings.all, [], "nothing to report, so a missing group is no problem for this push")
        XCTAssertEqual(content.threadIdentifier, NSEHelpers.defaultThreadIdentifier)
    }

    func testTheInfoPlistWithoutTheKeyGivesNoGroupAndOneWarning() {
        let warnings = capturedWarnings()
        XCTAssertNil(NSEProcessor.appGroupId(in: Bundle(for: EdgeCaseTests.self)))
        XCTAssertEqual(warnings.all.count, 1)
    }

    // MARK: - 3. Clock skew

    /// The backend checks the signature of every request inside a five-minute window;
    /// a device whose clock is off gets 401 `{"error":"signature_expired"}`. The backend generates no
    /// fixture for it, so the answer is built here from the documented shape.
    func testAClockSkewAnswerIsATypedError() async throws {
        StubURLProtocol.stubbedStatusCode = 401
        StubURLProtocol.stubbedData = Data(#"{"error":"signature_expired"}"#.utf8)
        let transport = try EspressoTransport.stubbed()

        do {
            _ = try await transport.send(EspressoRequest(method: "POST", path: "/v1/devices/identify"), op: "identify")
            XCTFail("a 401 must throw")
        } catch let error as EspressoNotifyError {
            guard case .http(let status, let code, let retryAfter, let path) = error else {
                return XCTFail("expected EspressoNotifyError.http, got \(error)")
            }
            XCTAssertEqual(status, 401)
            XCTAssertEqual(code, "signature_expired")
            XCTAssertNil(retryAfter)
            XCTAssertEqual(path, "/v1/devices/identify")
            XCTAssertEqual(error.errorDescription,
                           "[espresso-notify] request failed: HTTP 401: Unauthorized — /v1/devices/identify")
        }
    }
}
