// The extension attaches the image the backend names, keeps
// the thread id, and shows the push without the image when the download fails.
//
// Payloads come from the contract fixtures: `apns_image.json` (top-level `image`),
// `apns_category_thread.json` (`aps.thread-id`) and `fcm_legacy_full.json` (the FCM message whose
// `apns.fcm_options.image` Firebase delivers as the top-level `fcm_options` key).

import XCTest
import UserNotifications
@testable import EspressoNotify

/// Answers every request by waiting, never replying, until the task is stopped.
private final class HangingURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

/// Sends one byte every 50 ms for as long as it is not stopped: no idle timeout ever fires, so
/// only a deadline on the whole download can end it.
private final class TrickleURLProtocol: URLProtocol, @unchecked Sendable {
    private var running = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        running = true
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        DispatchQueue.global().async { [self] in
            while running {
                client?.urlProtocol(self, didLoad: Data([0x01]))
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }
    override func stopLoading() { running = false }
}

final class NSEImageThreadTests: XCTestCase {

    private let imageURL = "https://cdn.example.test/offers/spring.png"

    override func setUp() {
        super.setUp()
        StubURLProtocol.stubbedStatusCode = 200
        StubURLProtocol.stubbedData = Data()
        StubURLProtocol.stubbedHeaders = [:]
        StubURLProtocol.stubbedError = nil
        StubURLProtocol.lastRequest = nil
    }

    private func session(_ proto: URLProtocol.Type = StubURLProtocol.self) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [proto]
        return URLSession(configuration: cfg)
    }

    /// What iOS hands the extension for an FCM push: the message `data` keys at the top, the
    /// `apns.fcm_options` as `fcm_options`, the `apns.payload.aps` as `aps`.
    private func deliveredFCMUserInfo() throws -> [AnyHashable: Any] {
        let message = try XCTUnwrap(try ContractFixtures.object("fcm_legacy_full.json")["message"] as? [String: Any])
        let apns = try XCTUnwrap(message["apns"] as? [String: Any])
        var info = try XCTUnwrap(message["data"] as? [String: Any])
        info["fcm_options"] = apns["fcm_options"]
        info["aps"] = (apns["payload"] as? [String: Any])?["aps"]
        return info
    }

    // MARK: - Which key names the image

    func testTheAPNsImageKeyIsRead() throws {
        let info = try ContractFixtures.object("apns_image.json")
        XCTAssertEqual(NSEHelpers.parseImageURL(from: info)?.absoluteString, imageURL)
    }

    func testTheFCMOptionsImageIsRead() throws {
        let info = try deliveredFCMUserInfo()
        XCTAssertNil(info["image"], "an FCM push has no top-level image key")
        XCTAssertEqual(NSEHelpers.parseImageURL(from: info)?.absoluteString, imageURL)
    }

    func testMediaURLRemainsAFallback() {
        let info: [AnyHashable: Any] = ["media_url": "https://legacy.example.test/a.jpg"]
        XCTAssertEqual(NSEHelpers.parseImageURL(from: info)?.absoluteString, "https://legacy.example.test/a.jpg")
    }

    func testTheKeysAreReadInOrder() {
        let all: [AnyHashable: Any] = [
            "image": "https://a.example.test/1.png",
            "fcm_options": ["image": "https://b.example.test/2.png"],
            "media_url": "https://c.example.test/3.png",
        ]
        XCTAssertEqual(NSEHelpers.parseImageURL(from: all)?.host, "a.example.test")
        var noImage = all; noImage["image"] = nil
        XCTAssertEqual(NSEHelpers.parseImageURL(from: noImage)?.host, "b.example.test")
        noImage["fcm_options"] = nil
        XCTAssertEqual(NSEHelpers.parseImageURL(from: noImage)?.host, "c.example.test")
    }

    func testAnUnusableValueFallsThroughToTheNextKey() {
        let info: [AnyHashable: Any] = [
            "image": "file:///private/var/secret.png",
            "fcm_options": ["image": 42],
            "media_url": "https://c.example.test/3.png",
        ]
        XCTAssertEqual(NSEHelpers.parseImageURL(from: info)?.host, "c.example.test")
        for bad in ["", "/relative/a.png", "ftp://x.example.test/a.png", "file:///a.png", "https://"] {
            XCTAssertNil(NSEHelpers.parseImageURL(from: ["image": bad]), "\(bad) must not be an image URL")
        }
        XCTAssertNil(NSEHelpers.parseImageURL(from: [:]))
    }

    // MARK: - The thread id

    func testTheApsThreadIdIsKept() throws {
        let info = try ContractFixtures.object("apns_category_thread.json")
        XCTAssertEqual((info["aps"] as? [String: Any])?["thread-id"] as? String, "offers-thread")
        XCTAssertEqual(NSEHelpers.resolveThreadIdentifier(from: info), "offers-thread")
        XCTAssertEqual(NSEHelpers.resolveThreadIdentifier(from: try deliveredFCMUserInfo()), "offers-thread")
    }

    func testTheApsThreadIdBeatsTheCustomKeyAndTheDefault() {
        let info: [AnyHashable: Any] = ["aps": ["thread-id": "from-aps"], "thread_id": "from-custom"]
        XCTAssertEqual(NSEHelpers.resolveThreadIdentifier(from: info), "from-aps")
        XCTAssertEqual(NSEHelpers.resolveThreadIdentifier(from: ["thread_id": "from-custom"]), "from-custom")
        XCTAssertEqual(NSEHelpers.resolveThreadIdentifier(from: ["aps": ["thread-id": ""]]),
                       NSEHelpers.defaultThreadIdentifier)
        XCTAssertEqual(NSEHelpers.resolveThreadIdentifier(from: [:]), NSEHelpers.defaultThreadIdentifier)
    }

    func testTheExtensionKeepsTheThreadIdTheSystemSet() throws {
        let content = UNMutableNotificationContent()
        content.userInfo = try ContractFixtures.object("apns_category_thread.json")
        content.threadIdentifier = "offers-thread"   // the system copies aps.thread-id here
        XCTAssertEqual(NSEHelpers.threadIdentifier(for: content), "offers-thread")

        // A thread id already on the content (the system's, or one the app's own subclass set
        // before calling super) is never replaced by what the payload says.
        content.threadIdentifier = "set-before-the-extension"
        XCTAssertEqual(NSEHelpers.threadIdentifier(for: content), "set-before-the-extension")

        let bare = UNMutableNotificationContent()
        bare.userInfo = ["thread_id": "custom"]
        XCTAssertEqual(NSEHelpers.threadIdentifier(for: bare), "custom")
        XCTAssertEqual(NSEHelpers.threadIdentifier(for: UNMutableNotificationContent()),
                       NSEHelpers.defaultThreadIdentifier)
    }

    // MARK: - The download

    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_nse_img_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testAnImageWithinTheLimitsIsStored() async throws {
        let bytes = Data(repeating: 0x89, count: 2_048)
        StubURLProtocol.stubbedData = bytes
        StubURLProtocol.stubbedHeaders = ["Content-Type": "image/png"]
        let dir = try temporaryDirectory()

        let file = await NSEImage.download(from: URL(string: imageURL)!, session: session(), directory: dir)

        let stored = try XCTUnwrap(file)
        XCTAssertEqual(try Data(contentsOf: stored), bytes)
        XCTAssertEqual(stored.pathExtension, "png")
        XCTAssertEqual(stored.deletingLastPathComponent().standardizedFileURL, dir.standardizedFileURL)
    }

    func testTheExtensionFallsBackToTheUrlExtensionThenJpg() async throws {
        StubURLProtocol.stubbedData = Data(repeating: 1, count: 16)
        let dir = try temporaryDirectory()
        let withExt = await NSEImage.download(from: URL(string: "https://cdn.example.test/a.gif")!,
                                              session: session(), directory: dir)
        XCTAssertEqual(withExt?.pathExtension, "gif")
        let bare = await NSEImage.download(from: URL(string: "https://cdn.example.test/image")!,
                                           session: session(), directory: dir)
        XCTAssertEqual(bare?.pathExtension, "jpg")
    }

    func testAnImageOverFourMegabytesIsRefused() async throws {
        XCTAssertEqual(NSEImage.maxBytes, 4 * 1024 * 1024)
        StubURLProtocol.stubbedData = Data(repeating: 1, count: NSEImage.maxBytes + 1)
        let dir = try temporaryDirectory()
        let file = await NSEImage.download(from: URL(string: imageURL)!, session: session(), directory: dir)
        XCTAssertNil(file, "a body over 4 MB announced by no header is cut while streaming")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])

        StubURLProtocol.stubbedData = Data(repeating: 1, count: NSEImage.maxBytes)
        let exact = await NSEImage.download(from: URL(string: imageURL)!, session: session(), directory: dir)
        XCTAssertNotNil(exact, "exactly 4 MB is allowed")
    }

    func testAnAnnouncedSizeOverFourMegabytesIsRefusedBeforeReading() async throws {
        StubURLProtocol.stubbedData = Data(repeating: 1, count: 16)
        StubURLProtocol.stubbedHeaders = ["Content-Length": String(NSEImage.maxBytes + 1)]
        let file = await NSEImage.download(from: URL(string: imageURL)!, session: session(),
                                           directory: try temporaryDirectory())
        XCTAssertNil(file)
    }

    func testAFailedAnswerGivesNoImage() async throws {
        StubURLProtocol.stubbedData = Data(repeating: 1, count: 16)
        for status in [404, 500] {
            StubURLProtocol.stubbedStatusCode = status
            let file = await NSEImage.download(from: URL(string: imageURL)!, session: session(),
                                               directory: try temporaryDirectory())
            XCTAssertNil(file, "HTTP \(status)")
        }
        StubURLProtocol.stubbedStatusCode = 200
        StubURLProtocol.stubbedError = URLError(.notConnectedToInternet)
        let offline = await NSEImage.download(from: URL(string: imageURL)!, session: session(),
                                              directory: try temporaryDirectory())
        XCTAssertNil(offline)
        StubURLProtocol.stubbedError = nil
        StubURLProtocol.stubbedData = Data()
        let empty = await NSEImage.download(from: URL(string: imageURL)!, session: session(),
                                            directory: try temporaryDirectory())
        XCTAssertNil(empty, "an empty body is not an image")
    }

    func testASlowDownloadIsCutAtTheTimeout() async throws {
        XCTAssertEqual(NSEImage.timeout, 10)
        let started = Date()
        let file = await NSEImage.download(from: URL(string: imageURL)!, session: session(HangingURLProtocol.self),
                                           timeout: 0.3, directory: try temporaryDirectory())
        XCTAssertNil(file)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "the deadline, not the transport, ends the wait")
    }

    func testADownloadThatKeepsTricklingIsCutAtTheDeadline() async throws {
        let started = Date()
        let file = await NSEImage.download(from: URL(string: imageURL)!, session: session(TrickleURLProtocol.self),
                                           timeout: 0.4, directory: try temporaryDirectory())
        XCTAssertNil(file)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(elapsed, 0.3)
        XCTAssertLessThan(elapsed, 3, "the whole download is bounded, not only the silence between bytes")
    }
}

// feature: delivery.rich-image
