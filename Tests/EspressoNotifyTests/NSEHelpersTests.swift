// Tests for the EspressoNotificationServiceBase helper functions.
//
// UNNotificationServiceExtension itself cannot be instantiated or exercised under
// swift test on macOS (it requires an iOS runtime + App Extension host). So the pure helper
// logic is extracted into testable functions:
//
//   - parseMediaURL(from:)        — extract media_url String → URL
//   - parseNotificationId(from:) — extract notificationId / notification_id → UInt
//   - shouldMutateBadge(apsPayload:existingBadge:) — decide whether badge should be mutated
//   - parseBadge(apsPayload:) -> Int? — read the badge integer from aps dict
//
// These tests were written BEFORE the implementation (TDD) and will fail until the
// EspressoNotifyServiceExtension target exports the helpers.
//
// NOTE: `@testable import EspressoNotifyServiceExtension` cannot be used because
// the target is not a library with testable-imports enabled in swift test (the
// EspressoNotifyTests target only lists EspressoNotify and EspressoNotifyFCM as
// dependencies). The helpers are therefore placed in EspressoNotify
// (`Sources/EspressoNotify/notifications/NSEHelpers.swift`) and exported from
// there so the NSE target (which depends on Core) can use them and tests can reach them.

import XCTest
@testable import EspressoNotify

final class NSEHelpersTests: XCTestCase {

    // MARK: - parseMediaURL

    func testParseMediaURL_validHTTPS() {
        let info: [AnyHashable: Any] = ["media_url": "https://example.com/image.jpg"]
        let url = NSEHelpers.parseMediaURL(from: info)
        XCTAssertEqual(url?.absoluteString, "https://example.com/image.jpg")
    }

    func testParseMediaURL_missingKey_returnsNil() {
        let info: [AnyHashable: Any] = ["notification_id": 42]
        let url = NSEHelpers.parseMediaURL(from: info)
        XCTAssertNil(url)
    }

    func testParseMediaURL_nonStringValue_returnsNil() {
        let info: [AnyHashable: Any] = ["media_url": 12345]
        let url = NSEHelpers.parseMediaURL(from: info)
        XCTAssertNil(url)
    }

    func testParseMediaURL_invalidURL_returnsNil() {
        // URL(string:) on macOS percent-encodes most strings into something parseable,
        // so we use a string that is structurally invalid for our use-case: one without
        // a scheme — UNNotificationAttachment requires an absolute URL with a scheme.
        // We validate scheme presence (http or https) to reject relative/scheme-less strings.
        let info: [AnyHashable: Any] = ["media_url": "/relative/path/no-scheme"]
        let url = NSEHelpers.parseMediaURL(from: info)
        XCTAssertNil(url, "Relative URLs without a scheme must be rejected")
    }

    func testParseMediaURL_emptyString_returnsNil() {
        let info: [AnyHashable: Any] = ["media_url": ""]
        let url = NSEHelpers.parseMediaURL(from: info)
        XCTAssertNil(url)
    }

    // MARK: - parseNotificationId

    func testParseNotificationId_notificationIdKey_NSNumber() {
        let info: [AnyHashable: Any] = ["notification_id": NSNumber(value: 42)]
        XCTAssertEqual(NSEHelpers.parseNotificationId(from: info), 42)
    }

    func testParseNotificationId_notificationIdCamelCase_NSNumber() {
        let info: [AnyHashable: Any] = ["notificationId": NSNumber(value: 99)]
        XCTAssertEqual(NSEHelpers.parseNotificationId(from: info), 99)
    }

    func testParseNotificationId_camelCaseTakesPrecedenceOverSnakeCase() {
        // Both keys present — camelCase takes precedence (mirrors NotificationCenterDelegateAdapter)
        let info: [AnyHashable: Any] = ["notificationId": NSNumber(value: 1), "notification_id": NSNumber(value: 2)]
        XCTAssertEqual(NSEHelpers.parseNotificationId(from: info), 1)
    }

    func testParseNotificationId_missingKey_returnsNil() {
        let info: [AnyHashable: Any] = ["media_url": "https://x.com/img.jpg"]
        XCTAssertNil(NSEHelpers.parseNotificationId(from: info))
    }

    func testParseNotificationId_nonNumericValue_returnsNil() {
        let info: [AnyHashable: Any] = ["notification_id": "not-a-number"]
        XCTAssertNil(NSEHelpers.parseNotificationId(from: info))
    }

    func testParseNotificationId_zero_isValid() {
        // notification_id is an auto-increment UInt (starts at 1 in the backend), so 0
        // will not appear in practice, but the parser must not filter it out — 0 is a
        // valid UInt and parseNotificationId should not treat any numeric value as sentinel.
        let info: [AnyHashable: Any] = ["notification_id": NSNumber(value: 0)]
        XCTAssertEqual(NSEHelpers.parseNotificationId(from: info), 0)
    }

    func testParseNotificationId_intValue() {
        // Some servers may send a plain Int rather than NSNumber
        let info: [AnyHashable: Any] = ["notification_id": 77 as Int]
        XCTAssertEqual(NSEHelpers.parseNotificationId(from: info), 77)
    }

    // MARK: - parseBadge

    func testParseBadge_apsDict_intBadge() {
        let aps: [String: Any] = ["badge": 5]
        XCTAssertEqual(NSEHelpers.parseBadge(apsPayload: aps), 5)
    }

    func testParseBadge_apsDict_nsnumberBadge() {
        let aps: [String: Any] = ["badge": NSNumber(value: 12)]
        XCTAssertEqual(NSEHelpers.parseBadge(apsPayload: aps), 12)
    }

    func testParseBadge_missingBadgeKey_returnsNil() {
        let aps: [String: Any] = ["alert": "Hello"]
        XCTAssertNil(NSEHelpers.parseBadge(apsPayload: aps))
    }

    func testParseBadge_nilAps_returnsNil() {
        XCTAssertNil(NSEHelpers.parseBadge(apsPayload: nil))
    }

    func testParseBadge_zeroBadge_valid() {
        let aps: [String: Any] = ["badge": 0]
        XCTAssertEqual(NSEHelpers.parseBadge(apsPayload: aps), 0)
    }

    // MARK: - shouldMutateBadge

    func testShouldMutateBadge_apsBadgeAlreadySet_returnsFalse() {
        // The NSE should NOT override a badge the server already set (`aps.badge`).
        let aps: [String: Any] = ["badge": 3]
        XCTAssertFalse(NSEHelpers.shouldMutateBadge(apsPayload: aps))
    }

    func testShouldMutateBadge_noBadgeInAps_returnsTrue() {
        // No badge in payload — NSE may set it (e.g. increment / clear)
        let aps: [String: Any] = ["alert": "Hello"]
        XCTAssertTrue(NSEHelpers.shouldMutateBadge(apsPayload: aps))
    }

    func testShouldMutateBadge_nilAps_returnsTrue() {
        XCTAssertTrue(NSEHelpers.shouldMutateBadge(apsPayload: nil))
    }

    // MARK: - extractAps

    func testExtractAps_presentInUserInfo() {
        let info: [AnyHashable: Any] = ["aps": ["alert": "Hi", "badge": 1]]
        let aps = NSEHelpers.extractAps(from: info)
        XCTAssertNotNil(aps)
        XCTAssertEqual(aps?["badge"] as? Int, 1)
    }

    func testExtractAps_missingKey_returnsNil() {
        let info: [AnyHashable: Any] = ["notification_id": 1]
        XCTAssertNil(NSEHelpers.extractAps(from: info))
    }

    func testExtractAps_nonDictValue_returnsNil() {
        let info: [AnyHashable: Any] = ["aps": "invalid"]
        XCTAssertNil(NSEHelpers.extractAps(from: info))
    }

    // MARK: - buildReceivedPayload
    //
    // Requires a TESTABLE helper (pure function, no side effects) that produces
    // the JSON body for POST /v1/notifications/track { event:"received" }.
    // The NSE calls this helper — tests exercise it without a live UNNotificationServiceExtension.

    func testBuildReceivedPayload_containsEventReceived() {
        guard let data = NSEHelpers.buildReceivedPayload(notificationId: 10, pushToken: "tok") else {
            XCTFail("buildReceivedPayload must return non-nil for valid inputs")
            return
        }
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(obj?["event"] as? String, "received")
    }

    func testBuildReceivedPayload_containsNotificationId() {
        guard let data = NSEHelpers.buildReceivedPayload(notificationId: 42, pushToken: "tok") else {
            XCTFail("buildReceivedPayload must return non-nil for valid inputs")
            return
        }
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(obj?["notification_id"] as? Int, 42)
    }

    func testBuildReceivedPayload_containsPushToken() {
        guard let data = NSEHelpers.buildReceivedPayload(notificationId: 1, pushToken: "my-apns-token") else {
            XCTFail("buildReceivedPayload must return non-nil for valid inputs")
            return
        }
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(obj?["push_token"] as? String, "my-apns-token")
    }

    func testBuildReceivedPayload_isDeterministic() {
        // Same inputs must produce byte-identical output — required for the store's byte-exact dedup.
        let d1 = NSEHelpers.buildReceivedPayload(notificationId: 5, pushToken: "abc")
        let d2 = NSEHelpers.buildReceivedPayload(notificationId: 5, pushToken: "abc")
        XCTAssertNotNil(d1)
        XCTAssertNotNil(d2)
        XCTAssertEqual(d1, d2, "buildReceivedPayload must be deterministic (sortedKeys)")
    }

    func testBuildReceivedPayload_differentInputs_differentOutput() {
        let d1 = NSEHelpers.buildReceivedPayload(notificationId: 1, pushToken: "tok-a")
        let d2 = NSEHelpers.buildReceivedPayload(notificationId: 2, pushToken: "tok-b")
        XCTAssertNotEqual(d1, d2)
    }

    func testBuildReceivedPayload_emptyToken_stillValid() {
        // Empty push_token is valid (mirrors EventTracker's empty-string fallback).
        let data = NSEHelpers.buildReceivedPayload(notificationId: 0, pushToken: "")
        XCTAssertNotNil(data, "buildReceivedPayload must return Data even with empty pushToken")
    }

    // MARK: - buildTrackURLRequest

    func testBuildTrackURLRequest_method_isPOST() {
        let baseURL = URL(string: "https://api.example.com")!
        let body = Data("{\"event\":\"received\"}".utf8)
        let req = NSEHelpers.buildTrackURLRequest(baseURL: baseURL, projectId: "pk_test", body: body)
        XCTAssertNotNil(req)
        XCTAssertEqual(req?.httpMethod, "POST")
    }

    func testBuildTrackURLRequest_hasAuthorizationHeader() {
        let baseURL = URL(string: "https://api.example.com")!
        let body = Data("{\"event\":\"received\"}".utf8)
        let req = NSEHelpers.buildTrackURLRequest(baseURL: baseURL, projectId: "pk_test123", body: body)
        XCTAssertEqual(req?.value(forHTTPHeaderField: "Authorization"), "Bearer pk_test123")
    }

    func testBuildTrackURLRequest_hasContentTypeJSON() {
        let baseURL = URL(string: "https://api.example.com")!
        let body = Data("{\"event\":\"received\"}".utf8)
        let req = NSEHelpers.buildTrackURLRequest(baseURL: baseURL, projectId: "pk_test", body: body)
        XCTAssertEqual(req?.value(forHTTPHeaderField: "Content-Type"), "application/json")
    }

    func testBuildTrackURLRequest_urlPathIsTrackEndpoint() {
        let baseURL = URL(string: "https://api.example.com")!
        let body = Data()
        let req = NSEHelpers.buildTrackURLRequest(baseURL: baseURL, projectId: "pk_x", body: body)
        XCTAssertEqual(req?.url?.path, "/v1/notifications/track")
    }

    func testBuildTrackURLRequest_noDoubleSlashInURL() {
        // Regression guard: appendingPathComponent must not produce "//v1/notifications/track".
        let baseURL = URL(string: "https://api.example.com")!
        let body = Data()
        let req = NSEHelpers.buildTrackURLRequest(baseURL: baseURL, projectId: "pk_x", body: body)
        let urlStr = req?.url?.absoluteString ?? ""
        XCTAssertFalse(urlStr.contains("//v1"),
                       "URL must not contain double-slash before path: \(urlStr)")
    }

    func testBuildTrackURLRequest_bodyIsSet() {
        let baseURL = URL(string: "https://api.example.com")!
        let body = Data("{\"event\":\"received\"}".utf8)
        let req = NSEHelpers.buildTrackURLRequest(baseURL: baseURL, projectId: "pk_test", body: body)
        XCTAssertEqual(req?.httpBody, body)
    }

    // MARK: - makePinningDelegate (NSE pin-propagation)

    private let testSuiteName = "com.espresso.test.nse-pinning-\(ProcessInfo.processInfo.globallyUniqueString)"

    /// Pins present in App Group → delegate returned (non-nil).
    func testMakePinningDelegate_withPins_returnsNonNil() {
        let defaults = UserDefaults(suiteName: testSuiteName)!
        let rawPin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        defaults.set([rawPin], forKey: "espresso.pins")
        defaults.set("api.espressonotify.com", forKey: "espresso.pinnedHost")
        defer { defaults.removePersistentDomain(forName: testSuiteName) }

        let delegate = NSEHelpers.makePinningDelegate(appGroupId: testSuiteName)

        XCTAssertNotNil(delegate, "makePinningDelegate must return a PinningDelegate when pins are stored in App Group")
    }

    /// No pins in App Group → nil (default-trust / fail-open).
    func testMakePinningDelegate_noPins_returnsNil() {
        let defaults = UserDefaults(suiteName: testSuiteName)!
        defaults.set([], forKey: "espresso.pins") // empty array
        defer { defaults.removePersistentDomain(forName: testSuiteName) }

        let delegate = NSEHelpers.makePinningDelegate(appGroupId: testSuiteName)

        XCTAssertNil(delegate, "makePinningDelegate must return nil (default-trust) when pin list is empty")
    }

    /// No App Group id → nil (fail-open).
    func testMakePinningDelegate_nilAppGroupId_returnsNil() {
        let delegate = NSEHelpers.makePinningDelegate(appGroupId: nil)
        XCTAssertNil(delegate, "makePinningDelegate must return nil when appGroupId is nil")
    }

    /// Key absent from App Group → nil (fail-open).
    func testMakePinningDelegate_keyAbsent_returnsNil() {
        // Create a real suite but do NOT write "espresso.pins".
        let defaults = UserDefaults(suiteName: testSuiteName)!
        defaults.removeObject(forKey: "espresso.pins")
        defer { defaults.removePersistentDomain(forName: testSuiteName) }

        let delegate = NSEHelpers.makePinningDelegate(appGroupId: testSuiteName)

        XCTAssertNil(delegate, "makePinningDelegate must return nil when espresso.pins key is absent")
    }

    /// Default host used when espresso.pinnedHost is absent.
    func testMakePinningDelegate_defaultHostFallback_returnsNonNil() {
        let defaults = UserDefaults(suiteName: testSuiteName)!
        defaults.set(["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="], forKey: "espresso.pins")
        defaults.removeObject(forKey: "espresso.pinnedHost") // absent → default fallback
        defer { defaults.removePersistentDomain(forName: testSuiteName) }

        let delegate = NSEHelpers.makePinningDelegate(appGroupId: testSuiteName)

        XCTAssertNotNil(delegate, "makePinningDelegate must fall back to api.espressonotify.com host when espresso.pinnedHost is absent")
    }
}
