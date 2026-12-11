// `EspressoNotify.openNotificationSettings()`: the app's notification settings on iOS 16 and later,
// the app's settings page on iOS 15, nothing before `initialize`, and never a throw.

import XCTest
@testable import EspressoNotify

/// Stands in for the application: `notificationSettingsURL` is nil where the system has no such page (iOS 15).
private final class SpyOpener: URLOpening, @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    private let notificationURL: URL?
    private let appURL: URL?

    init(notificationSettings: String?, appSettings: String?) {
        notificationURL = notificationSettings.flatMap { URL(string: $0) }
        appURL = appSettings.flatMap { URL(string: $0) }
    }

    var opened: [String] { lock.withLock { urls.map(\.absoluteString) } }

    @MainActor var notificationSettingsURL: URL? { notificationURL }
    @MainActor var appSettingsURL: URL? { appURL }
    @MainActor func open(_ url: URL) { lock.withLock { urls.append(url) } }
}

final class OpenSettingsTests: XCTestCase {

    override func setUp() async throws {
        await EspressoNotify.destroy()
    }

    override func tearDown() async throws {
        await EspressoNotify.destroy()
    }

    private func start() throws {
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"),
                                      keychainBackend: InMemoryKeychainBackend())
    }

    // feature: registration.open-settings
    @MainActor
    func testOnIOS16TheNotificationSettingsOfTheAppAreOpened() throws {
        try start()
        let spy = SpyOpener(notificationSettings: "app-settings:notifications", appSettings: "app-settings:")
        EspressoNotify.openNotificationSettings(opener: spy)
        XCTAssertEqual(spy.opened, ["app-settings:notifications"])
    }

    // feature: registration.open-settings
    @MainActor
    func testOnIOS15TheSettingsOfTheAppAreOpened() throws {
        try start()
        let spy = SpyOpener(notificationSettings: nil, appSettings: "app-settings:")
        EspressoNotify.openNotificationSettings(opener: spy)
        XCTAssertEqual(spy.opened, ["app-settings:"])
    }

    // feature: registration.open-settings
    @MainActor
    func testBeforeInitializeNothingIsOpened() {
        let spy = SpyOpener(notificationSettings: "app-settings:notifications", appSettings: "app-settings:")
        EspressoNotify.openNotificationSettings(opener: spy)
        XCTAssertEqual(spy.opened, [])
        // The public call is just as quiet.
        EspressoNotify.openNotificationSettings()
        XCTAssertFalse(EspressoNotify.isInitialized)
    }

    // feature: registration.open-settings
    @MainActor
    func testWithNoAddressNothingIsOpenedAndNothingFails() throws {
        try start()
        let spy = SpyOpener(notificationSettings: nil, appSettings: nil)
        EspressoNotify.openNotificationSettings(opener: spy)
        XCTAssertEqual(spy.opened, [])
        // The public call on a host with no application never throws.
        EspressoNotify.openNotificationSettings()
    }
}
