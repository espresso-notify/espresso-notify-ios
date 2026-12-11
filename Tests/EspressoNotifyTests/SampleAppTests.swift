// The sample app wires the SDK the way an integrator must.
//
//   - the delegate hands the APNs token, the error and the remote notification to the SDK, as given
//   - the sample configuration: App Group, deep links on with a scheme-only allow-list, no pins
//   - the test notification has the shape of a server push: id, link, category with two buttons, image
//   - a tap is described with its button, reply and link
//   - the templates a new Xcode target copies are well-formed and name the entitlements the SDK needs
//
// The UIKit delegate class itself cannot be built by `swift test` on the macOS host; its methods
// are one-line calls to `PushForwarder`, and the iOS Simulator build (the package's build gate)
// compiles them.

import XCTest
import UserNotifications
@testable import EspressoNotify
@testable import EspressoNotifySampleApp

final class SampleAppTests: XCTestCase {


    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [Data] = []
        private var errors: [String] = []
        private var pushes: [[String: String]] = []
        func token(_ d: Data) { lock.withLock { tokens.append(d) } }
        func error(_ e: Error) { lock.withLock { errors.append(e.localizedDescription) } }
        func push(_ u: [AnyHashable: Any]) { lock.withLock { pushes.append(u as? [String: String] ?? [:]) } }
        var allTokens: [Data] { lock.withLock { tokens } }
        var allErrors: [String] { lock.withLock { errors } }
        var allPushes: [[String: String]] { lock.withLock { pushes } }
    }

    private struct Boom: LocalizedError { var errorDescription: String? { "no aps-environment entitlement" } }

    func testSA1_theDelegateForwardsWhatTheSystemGaveIt() async throws {
        let seen = Seen()
        let forwarder = PushForwarder(
            registered: { seen.token($0) },
            failed: { seen.error($0) },
            remote: { seen.push($0); return $0["notification_id"] != nil })

        let token = Data((0..<32).map { UInt8($0) })
        forwarder.didRegister(deviceToken: token)
        for _ in 0..<200 where seen.allTokens.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(seen.allTokens, [token], "the raw token, unchanged")

        forwarder.didFailToRegister(Boom())
        XCTAssertEqual(seen.allErrors, ["no aps-environment entitlement"])

        XCTAssertTrue(forwarder.didReceiveRemote(userInfo: ["notification_id": "42"]))
        XCTAssertFalse(forwarder.didReceiveRemote(userInfo: ["other": "push"]))
        XCTAssertEqual(seen.allPushes, [["notification_id": "42"], ["other": "push"]])
    }

    func testSA1b_theLiveForwarderIsTheSdk() throws {
        // Not initialized: the SDK ignores the calls and says whether the push is its own.
        EspressoNotify.runtime = nil
        XCTAssertFalse(PushForwarder.live.didReceiveRemote(userInfo: ["notification_id": "42"]))
        PushForwarder.live.didFailToRegister(Boom())          // no crash
        PushForwarder.live.didRegister(deviceToken: Data([1, 2, 3]))
    }


    func testSA2_theSampleConfigurationIsTheDocumentedOne() {
        let config = SampleConfig.make(onError: nil)
        XCTAssertEqual(config.projectId, "pk_YOUR_PROJECT_KEY", "a placeholder, never a real key")
        XCTAssertEqual(config.appGroupId, "group.com.example.espressosample")
        XCTAssertTrue(config.handleDeepLinks)
        XCTAssertEqual(config.deepLinkAllowList, ["espressosample://"])
        XCTAssertEqual(config.pins, [], "pinning is opt-in: no pin ships")
        XCTAssertFalse(config.requirePinning)
        XCTAssertTrue(config.autoTrack)
    }


    func testSA3_theTestNotificationHasTheShapeOfAServerPush() throws {
        XCTAssertEqual(NotificationID.parse(from: TestNotification.userInfo), TestNotification.notificationId,
                       "the SDK reads the id from it")
        XCTAssertEqual(TestNotification.userInfo["url"] as? String, "espressosample://offers/42")
        // The link passes the sample's own allow-list.
        let policy = DeepLinkPolicy(allowList: SampleConfig.make(onError: nil).deepLinkAllowList)
        XCTAssertEqual(policy.verdict(for: TestNotification.deepLink), .ok)
        XCTAssertEqual(policy.verdict(for: "https://example.com"), .notAllowed)

        let category = TestNotification.category
        XCTAssertEqual(category.identifier, TestNotification.categoryIdentifier)
        XCTAssertEqual(category.actions.map(\.identifier), [TestNotification.openActionIdentifier, TestNotification.laterActionIdentifier])

        let png = try XCTUnwrap(TestNotification.pngData())
        XCTAssertEqual(Array(png.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], "a PNG")

        let content = TestNotification.content()
        XCTAssertEqual(content.categoryIdentifier, TestNotification.categoryIdentifier)
        XCTAssertEqual(content.attachments.count, 1, "the image")
        XCTAssertEqual(content.userInfo["notification_id"] as? String, "42")
    }


    @MainActor
    func testSA4_aTapIsDescribed() {
        let body = EspressoNotifyOpenedEvent(notificationId: 42, payload: [:], url: nil, actionId: nil, replyText: nil)
        XCTAssertEqual(SampleModel.describe(body), "notification 42, body")
        let button = EspressoNotifyOpenedEvent(notificationId: 42, payload: [:], url: "espressosample://offers/42",
                                               actionId: "open_offer", replyText: nil)
        XCTAssertEqual(SampleModel.describe(button), "notification 42, button open_offer, link espressosample://offers/42")
        let reply = EspressoNotifyOpenedEvent(notificationId: 7, payload: [:], url: nil, actionId: "reply", replyText: "ok")
        XCTAssertEqual(SampleModel.describe(reply), "notification 7, button reply, reply \"ok\"")

        let noId = EspressoNotifyOpenedEvent(notificationId: nil, payload: [:], url: nil, actionId: nil, replyText: nil)
        XCTAssertEqual(SampleModel.describe(noId), "notification without an id, body")

        let model = SampleModel()
        model.record(button)
        XCTAssertEqual(model.tapCount, 1)
        XCTAssertEqual(model.lastTap, SampleModel.describe(button))
    }


    private var samples: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Samples")
    }

    private func plist(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: samples.appendingPathComponent(name))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], name)
    }

    func testSA5_theTemplatesAreWellFormedAndNameWhatTheSdkNeeds() throws {
        let appEntitlements = try plist("App.entitlements.template")
        XCTAssertEqual(appEntitlements["aps-environment"] as? String, "development")
        XCTAssertEqual(appEntitlements["com.apple.security.application-groups"] as? [String], ["group.com.example.espressosample"])
        XCTAssertNotNil(appEntitlements["com.apple.developer.devicecheck.appattest-environment"],
                        "App Attest needs its entitlement")

        let extensionEntitlements = try plist("NotificationService.entitlements.template")
        XCTAssertEqual(extensionEntitlements["com.apple.security.application-groups"] as? [String], ["group.com.example.espressosample"],
                       "the same group as the app")

        let appInfo = try plist("App.Info.plist.template")
        XCTAssertEqual(appInfo["UIBackgroundModes"] as? [String], ["remote-notification"])
        let urlTypes = try XCTUnwrap(appInfo["CFBundleURLTypes"] as? [[String: Any]])
        XCTAssertEqual(urlTypes.first?["CFBundleURLSchemes"] as? [String], ["espressosample"])

        let extensionInfo = try plist("NotificationService.Info.plist.template")
        XCTAssertEqual(extensionInfo["EspressoAppGroupId"] as? String, "group.com.example.espressosample",
                       "the extension reads its App Group from here")
        let nse = try XCTUnwrap(extensionInfo["NSExtension"] as? [String: Any])
        XCTAssertEqual(nse["NSExtensionPointIdentifier"] as? String, "com.apple.usernotifications.service")
        XCTAssertEqual(nse["NSExtensionPrincipalClass"] as? String, "$(PRODUCT_MODULE_NAME).NotificationService")
    }

    /// The old company name, put together here so this file does not spell it (a search of the
    /// SDK trees for the name must find nothing, this test included).
    private let oldCompanyName = ["caf", "feee"].joined()

    func testSA5b_noRealIdentifierIsInTheSample() throws {
        let roots = [samples, URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/EspressoNotifySampleApp")]
        for root in roots {
            for file in try FileManager.default.contentsOfDirectory(atPath: root.path) {
                let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
                XCTAssertNil(text.range(of: "pk_live_"), "\(file): a live key")
                XCTAssertNil(text.range(of: oldCompanyName, options: .caseInsensitive), "\(file): the old company name")
                XCTAssertNil(text.range(of: #"\b[A-Z0-9]{10}\.com\."#, options: .regularExpression), "\(file): a team id")
            }
        }
    }
}
