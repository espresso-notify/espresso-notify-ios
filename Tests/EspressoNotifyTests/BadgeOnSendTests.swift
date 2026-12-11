// The extension adds `espresso_badge_increment` to the count kept in the App Group and sets
// the badge to the sum; an `aps.badge` overwrites the stored count; `setBadgeCount` and the clear on open
// write the same count; without an App Group the increment counts over 0 with the one warning.
//
// feature: delivery.badge-on-send

import XCTest
import UserNotifications
@testable import EspressoNotify

private final class CountSpy: BadgeSettable, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int] = []
    var counts: [Int] { lock.withLock { values } }
    func setBadgeCount(_ count: Int) async { lock.withLock { values.append(count) } }
    func setFallbackBadge(_ count: Int) { lock.withLock { values.append(count) } }
}

private final class EmptyCenter: DeliveredNotificationCenter, @unchecked Sendable {
    func delivered() async -> [(identifier: String, userInfo: [AnyHashable: Any])] { [] }
    func remove(identifiers: [String]) {}
}

final class BadgeOnSendTests: XCTestCase {

    private var group = ""

    override func setUp() {
        super.setUp()
        group = "group.test.badge.\(UUID().uuidString)"
        NSEProcessor.resetWarning()
    }

    override func tearDown() {
        UserDefaults(suiteName: group)?.removePersistentDomain(forName: group)
        super.tearDown()
    }

    private func session() -> URLSession { URLSession(configuration: .ephemeral) }

    /// One push of the fixture through the extension code; returns the badge the content carries.
    @discardableResult
    private func receive(_ info: [AnyHashable: Any], appGroupId: String?) async -> Int? {
        let content = UNMutableNotificationContent()
        content.userInfo = info
        await NSEProcessor.process(content: content, userInfo: info, appGroupId: appGroupId, session: session()) { _, _ in }
        return content.badge?.intValue
    }

    private func fixture(increment: Any? = nil, badge: Int? = nil) throws -> [AnyHashable: Any] {
        var info = try ContractFixtures.object("apns_badge_increment.json")
        if let increment { info["espresso_badge_increment"] = increment }
        if let badge {
            var aps = info["aps"] as? [String: Any] ?? [:]
            aps["badge"] = badge
            info["aps"] = aps
            info["espresso_badge_increment"] = nil
        }
        return info
    }

    func testTheFixtureCarriesTheIncrementAndNoApsBadge() throws {
        let info = try fixture()
        XCTAssertEqual(BadgeCount.increment(in: info), 2)
        XCTAssertNil(BadgeCount.set(in: info))
    }

    func testTwoPushesWithIncrementOneGiveBadgeTwo() async throws {
        let info = try fixture(increment: "1")
        let first = await receive(info, appGroupId: group)
        let second = await receive(info, appGroupId: group)
        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 2)
        XCTAssertEqual(BadgeCount.read(appGroupId: group), 2)
    }

    func testANumberIncrementWorksLikeAString() async throws {
        let badge = await receive(try fixture(increment: 3), appGroupId: group)
        XCTAssertEqual(badge, 3)
    }

    func testASetOfFiveThenIncrementOneGivesSix() async throws {
        // The server sent `aps.badge: 5`: the system shows it and the extension stores it.
        let set = await receive(try fixture(badge: 5), appGroupId: group)
        XCTAssertNil(set, "the extension leaves an aps.badge to the system")
        XCTAssertEqual(BadgeCount.read(appGroupId: group), 5)
        let next = await receive(try fixture(increment: "1"), appGroupId: group)
        XCTAssertEqual(next, 6)
    }

    func testClearOnOpenThenIncrementOneGivesOne() async throws {
        _ = await receive(try fixture(increment: "1"), appGroupId: group)
        _ = await receive(try fixture(increment: "1"), appGroupId: group)
        XCTAssertEqual(BadgeCount.read(appGroupId: group), 2)

        let spy = CountSpy()
        let clearer = BadgeOnOpen(badge: spy, center: EmptyCenter(), appGroupId: group)
        clearer.clear()
        await clearer.waitIdle()
        XCTAssertEqual(spy.counts, [0])
        XCTAssertEqual(BadgeCount.read(appGroupId: group), 0)

        let next = await receive(try fixture(increment: "1"), appGroupId: group)
        XCTAssertEqual(next, 1)
    }

    func testSetBadgeCountWritesTheStoredCount() async throws {
        let spy = CountSpy()
        await EspressoNotify.setBadgeCount(7, badgeCenter: spy, appGroupId: group)
        XCTAssertEqual(spy.counts, [7])
        XCTAssertEqual(BadgeCount.read(appGroupId: group), 7)
        let next = await receive(try fixture(increment: "2"), appGroupId: group)
        XCTAssertEqual(next, 9)
    }

    func testANegativeSetDoesNotTouchTheStoredCount() async {
        BadgeCount.write(4, appGroupId: group)
        await EspressoNotify.setBadgeCount(-1, badgeCenter: CountSpy(), appGroupId: group)
        XCTAssertEqual(BadgeCount.read(appGroupId: group), 4)
    }

    func testWithoutAnAppGroupTheIncrementCountsOverZeroAndWarnsOnce() async throws {
        let lines = LockedValue<[String]>([])
        EspressoLog.level = .warn
        EspressoLog.sink = { level, text in if level == .warn { lines.withLock { $0.append(text) } } }
        defer { EspressoLog.sink = nil }
        let info = try fixture(increment: "1")
        let first = await receive(info, appGroupId: nil)
        let second = await receive(info, appGroupId: nil)
        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 1)
        XCTAssertEqual(lines.withLock { $0.filter { $0.contains("App Group") }.count }, 1)
    }

    func testAnInvalidIncrementLeavesTheBadgeAlone() async throws {
        for bad: Any in ["0", "100", "abc", -3] {
            let badge = await receive(try fixture(increment: bad), appGroupId: group)
            XCTAssertNil(badge, "\(bad)")
        }
        XCTAssertEqual(BadgeCount.read(appGroupId: group), 0)
    }

    func testAPushWithoutBadgeFieldsLeavesTheBadgeAlone() async {
        let badge = await receive(["aps": ["alert": "x"], "notificationId": "1"], appGroupId: group)
        XCTAssertNil(badge)
    }
}
