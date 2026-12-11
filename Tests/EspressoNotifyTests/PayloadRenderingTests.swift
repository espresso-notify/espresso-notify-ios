// What the extension does with each field of a push, field by field, through the
// same `NSEProcessor` the extension target runs, for the APNs shape and for the shape FCM delivers
// (`apns.fcm_options` arrives as the top-level `fcm_options` key, `apns.payload.aps` as `aps`).
//
// What the extension touches: image (attached), thread (kept or defaulted) and the `received` report.
// What it passes through untouched: title, body, subtitle, category, sound, badge. The system renders
// those from `aps` (the sound file must exist in the app bundle; the SDK never checks it). The headers
// `apns-collapse-id`, `apns-priority` and `apns-expiration` are read by APNs and never reach the app.
// `channel_id` has no meaning on iOS. A silent push never reaches the extension.
//
// feature: delivery.payload-rendering

import XCTest
import UserNotifications
@testable import EspressoNotify

final class PayloadRenderingTests: XCTestCase {

    private let imageURL = "https://cdn.example.test/offers/spring.png"
    private let group = "group.test.example"

    /// A valid 1x1 PNG, so the system accepts it as an attachment.
    private static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

    override func setUp() {
        super.setUp()
        StubURLProtocol.stubbedStatusCode = 200
        StubURLProtocol.stubbedData = Self.png
        StubURLProtocol.stubbedHeaders = ["Content-Type": "image/png"]
        StubURLProtocol.stubbedError = nil
        StubURLProtocol.lastRequest = nil
    }

    private func session() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    /// The payload as iOS hands it to the extension for an FCM push.
    private func fcmUserInfo(_ name: String = "fcm_legacy_full.json") throws -> [AnyHashable: Any] {
        let message = try XCTUnwrap(try ContractFixtures.object(name)["message"] as? [String: Any])
        let apns = try XCTUnwrap(message["apns"] as? [String: Any])
        var info = try XCTUnwrap(message["data"] as? [String: Any])
        info["fcm_options"] = apns["fcm_options"]
        info["aps"] = (apns["payload"] as? [String: Any])?["aps"]
        return info
    }

    /// The content the system builds from the payload: alert from `aps.alert` (APNs) or the FCM
    /// `notification`, thread, category, sound and badge copied from `aps`.
    private func content(for info: [AnyHashable: Any]) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.userInfo = info
        let aps = info["aps"] as? [String: Any]
        let alert = aps?["alert"] as? [String: Any]
        content.title = alert?["title"] as? String ?? "Flash sale"
        content.body = alert?["body"] as? String ?? "Two hours left"
        if let subtitle = alert?["subtitle"] as? String { content.subtitle = subtitle }
        if let thread = aps?["thread-id"] as? String { content.threadIdentifier = thread }
        if let category = aps?["category"] as? String { content.categoryIdentifier = category }
        if let badge = aps?["badge"] as? Int { content.badge = NSNumber(value: badge) }
        if aps?["sound"] as? String == "default" { content.sound = .default }
        return content
    }

    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(String, UInt)] = []
        func add(_ group: String, _ id: UInt) { lock.withLock { items.append((group, id)) } }
        var all: [(String, UInt)] { lock.withLock { items } }
    }

    @discardableResult
    private func run(_ content: UNMutableNotificationContent, info: [AnyHashable: Any],
                     appGroupId: String? = "group.test.example") async -> Reports {
        let reports = Reports()
        await NSEProcessor.process(content: content, userInfo: info, appGroupId: appGroupId, session: session()) {
            reports.add($0, $1)
        }
        return reports
    }

    // MARK: - image_url

    func testTheAPNsImageIsAttached() async throws {
        let info = try ContractFixtures.object("apns_image.json")
        let c = content(for: info)
        await run(c, info: info)
        XCTAssertEqual(c.attachments.count, 1)
        XCTAssertTrue(c.attachments[0].identifier.hasPrefix("espresso-media-"))
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, imageURL)
    }

    func testTheFCMImageIsAttached() async throws {
        let info = try fcmUserInfo()
        XCTAssertNil(info["image"], "an FCM push has no top-level image key")
        let c = content(for: info)
        await run(c, info: info)
        XCTAssertEqual(c.attachments.count, 1)
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.absoluteString, imageURL)
    }

    func testAFailedDownloadShowsThePushWithoutTheImage() async throws {
        StubURLProtocol.stubbedStatusCode = 404
        for info in [try ContractFixtures.object("apns_image.json"), try fcmUserInfo()] {
            let c = content(for: info)
            await run(c, info: info)
            XCTAssertTrue(c.attachments.isEmpty)
            XCTAssertEqual(c.title, "Flash sale")
            XCTAssertEqual(c.body, "Two hours left")
        }
    }

    func testAPushWithoutAnImageDownloadsNothing() async throws {
        let info = try ContractFixtures.object("apns_category_thread.json")
        let c = content(for: info)
        await run(c, info: info)
        XCTAssertTrue(c.attachments.isEmpty)
        XCTAssertNil(StubURLProtocol.lastRequest)
    }

    // MARK: - thread_id

    func testTheThreadOfAnAPNsPushIsKept() async throws {
        let info = try ContractFixtures.object("apns_category_thread.json")
        let c = content(for: info)
        await run(c, info: info)
        XCTAssertEqual(c.threadIdentifier, "offers-thread")
    }

    func testTheThreadOfAnFCMPushIsKept() async throws {
        let info = try fcmUserInfo()
        let c = content(for: info)
        await run(c, info: info)
        XCTAssertEqual(c.threadIdentifier, "offers-thread")
    }

    func testTheCustomThreadKeyAndTheDefaultFillAnEmptyThread() async {
        let custom: [AnyHashable: Any] = ["thread_id": "custom", "notificationId": "1"]
        let a = content(for: custom)
        await run(a, info: custom)
        XCTAssertEqual(a.threadIdentifier, "custom")

        let none: [AnyHashable: Any] = ["notificationId": "1"]
        let b = content(for: none)
        await run(b, info: none)
        XCTAssertEqual(b.threadIdentifier, NSEHelpers.defaultThreadIdentifier)
    }

    // MARK: - category, sound, badge, alert: passed through

    func testCategorySoundBadgeAndAlertArePassedThrough() async throws {
        let apns = try ContractFixtures.object("apns_image.json")
        for info in [apns, try fcmUserInfo()] {
            let c = content(for: info)
            await run(c, info: info)
            XCTAssertEqual(c.categoryIdentifier, "offer_actions")
            XCTAssertEqual(c.sound, UNNotificationSound.default)
            XCTAssertEqual(c.badge, 3)
            XCTAssertEqual(c.title, "Flash sale")
            XCTAssertEqual(c.body, "Two hours left")
        }
    }

    func testAnUnsetSoundAndCategoryStayUnset() async {
        let info: [AnyHashable: Any] = ["aps": ["alert": ["title": "t", "body": "b"]], "notificationId": "1"]
        let c = content(for: info)
        await run(c, info: info)
        XCTAssertNil(c.sound)
        XCTAssertEqual(c.categoryIdentifier, "")
        XCTAssertNil(c.badge)
    }

    func testASoundFileNameIsNotCheckedAgainstTheBundle() async {
        let info: [AnyHashable: Any] = ["aps": ["sound": "chime.caf"], "notificationId": "1"]
        let c = content(for: info)
        c.sound = UNNotificationSound(named: UNNotificationSoundName("chime.caf"))
        let before = c.sound
        await run(c, info: info)
        XCTAssertEqual(c.sound, before)
    }

    func testTheSubtitleOfTheAlertIsLeftToTheSystem() async {
        let info: [AnyHashable: Any] = ["aps": ["alert": ["title": "t", "body": "b", "subtitle": "s"]], "notificationId": "1"]
        let c = content(for: info)
        await run(c, info: info)
        XCTAssertEqual(c.subtitle, "s")
    }

    // MARK: - received

    func testReceivedIsReportedForBothShapesAndNeverWithoutAGroupOrId() async throws {
        let apns = try ContractFixtures.object("apns_image.json")
        let r1 = await run(content(for: apns), info: apns)
        XCTAssertEqual(r1.all.map { $0.1 }, [8123])
        XCTAssertEqual(r1.all.first?.0, group)
        let fcm = try fcmUserInfo()
        let r2 = await run(content(for: fcm), info: fcm)
        XCTAssertEqual(r2.all.map { $0.1 }, [8123])

        let noGroup = await run(content(for: apns), info: apns, appGroupId: nil)
        XCTAssertTrue(noGroup.all.isEmpty)
        let noId = await run(content(for: [:]), info: ["aps": ["alert": ["title": "t"]]])
        XCTAssertTrue(noId.all.isEmpty)
    }

    func testAMissingContentStillReports() async throws {
        let info = try ContractFixtures.object("apns_image.json")
        let reports = Reports()
        await NSEProcessor.process(content: nil, userInfo: info, appGroupId: group, session: session()) {
            reports.add($0, $1)
        }
        XCTAssertEqual(reports.all.map { $0.1 }, [8123])
        XCTAssertNil(StubURLProtocol.lastRequest, "no content, nothing to attach, no download")
    }
}
