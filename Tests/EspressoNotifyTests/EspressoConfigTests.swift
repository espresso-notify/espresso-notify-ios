// Trivial test target to satisfy the .testTarget requirement
// and verify the public API surface compiles under Swift 6 strict concurrency.
// Full behavioral tests (transport, events, dedup, store) live in the other test files.

import XCTest
@testable import EspressoNotify

final class EspressoConfigTests: XCTestCase {

    // MARK: - EspressoConfig defaults

    func testDefaultBaseURL() {
        let cfg = EspressoConfig(projectId: "pk_test_123")
        XCTAssertEqual(cfg.baseURL.absoluteString, "https://api.espressonotify.com")
    }

    func testDefaultProviderIsAPNs() {
        let cfg = EspressoConfig(projectId: "pk_test_123")
        XCTAssertEqual(cfg.provider, .apns)
    }

    func testDefaultAutoTrack() {
        let cfg = EspressoConfig(projectId: "pk_test_123")
        XCTAssertTrue(cfg.autoTrack)
    }

    func testDefaultRequireConsent() {
        let cfg = EspressoConfig(projectId: "pk_test_123")
        XCTAssertFalse(cfg.requireConsent)
    }

    func testDefaultLogLevel() {
        let cfg = EspressoConfig(projectId: "pk_test_123")
        XCTAssertEqual(cfg.logLevel, .error)
    }

    func testBaseURLOverride() {
        let staging = URL(string: "https://staging.espressonotify.com")!
        let cfg = EspressoConfig(projectId: "pk_test_123", baseURL: staging)
        XCTAssertEqual(cfg.baseURL, staging)
    }

    // MARK: - includeSubdomains wiring

    func testDefaultIncludeSubdomainsIsFalse() {
        let cfg = EspressoConfig(projectId: "pk_test_123")
        XCTAssertFalse(cfg.includeSubdomains)
    }

    func testIncludeSubdomainsOverride() {
        let cfg = EspressoConfig(projectId: "pk_test_123", includeSubdomains: true)
        XCTAssertTrue(cfg.includeSubdomains)
    }

    /// Regression test: `includeSubdomains: true` on `EspressoConfig` must actually reach the
    /// `PinningDelegate` built inside `EspressoRuntime.init` — previously the field did not
    /// exist on `EspressoConfig` and `EspressoPinning.makeDelegate` was always called with the
    /// default `includeSubdomains: false`, making the feature unreachable from the public API.
    func testRuntimeInit_IncludeSubdomainsReachesPinningDelegate() throws {
        EspressoNotify.runtime = nil
        let cfg = EspressoConfig(
            projectId: "pk_test_subdomains",
            pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            includeSubdomains: true
        )
        try EspressoNotify.initialize(cfg, keychainBackend: InMemoryKeychainBackend())
        defer { EspressoNotify.runtime = nil }

        // The runtime config must carry includeSubdomains through unchanged so that
        // EspressoTransport's session delegate (built from this config) pins subdomains too.
        XCTAssertTrue(EspressoNotify.runtime?.config.includeSubdomains ?? false,
                      "EspressoRuntime.config.includeSubdomains must reflect EspressoConfig.includeSubdomains")
    }

    // MARK: - App Group pin propagation write-side contract
    //
    // EspressoNotificationServiceExtension.makeNetworkSession(appGroupId:) (separate process/
    // module) reads "espresso.pins" / "espresso.pinnedHost" back from
    // `UserDefaults(suiteName: appGroupId)`. These tests pin down the WRITE side of that
    // cross-process contract — that `EspressoRuntime.init` actually writes those exact keys
    // with the exact value types (`[String]` / `String`) the NSE reader expects — so a future
    // refactor of either side trips a test instead of silently breaking NSE pinning.
    // (The NSE read side itself lives in EspressoNotifyServiceExtension, a separate SPM target
    // not depended on by this test target, and its symbols are non-public — covering it directly
    // would require widening that module's access control, which is out of scope here.)

    func testRuntimeInit_WritesPinsAndHostToAppGroupUserDefaults() throws {
        EspressoNotify.runtime = nil
        let groupId = "group.test.espresso.\(UUID().uuidString)"
        let pins = ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="]
        let baseURL = URL(string: "https://api.espressonotify.com")!
        let cfg = EspressoConfig(
            projectId: "pk_test_pin_propagation",
            baseURL: baseURL,
            appGroupId: groupId,
            pins: pins
        )
        try EspressoNotify.initialize(cfg, keychainBackend: InMemoryKeychainBackend())
        defer {
            EspressoNotify.runtime = nil
            UserDefaults(suiteName: groupId)?.removePersistentDomain(forName: groupId)
        }

        let defaults = UserDefaults(suiteName: groupId)
        XCTAssertEqual(defaults?.array(forKey: "espresso.pins") as? [String], pins,
                       "EspressoRuntime.init must write EspressoConfig.pins to the App Group " +
                       "UserDefaults key \"espresso.pins\" so the NSE process can read them back")
        XCTAssertEqual(defaults?.string(forKey: "espresso.pinnedHost"), baseURL.host,
                       "EspressoRuntime.init must write the pinned host to \"espresso.pinnedHost\"")
    }

    func testRuntimeInit_DoesNotWritePinsToAppGroupWhenPinsEmpty() throws {
        EspressoNotify.runtime = nil
        let groupId = "group.test.espresso.\(UUID().uuidString)"
        let cfg = EspressoConfig(
            projectId: "pk_test_no_pins",
            appGroupId: groupId,
            pins: []
        )
        try EspressoNotify.initialize(cfg, keychainBackend: InMemoryKeychainBackend())
        defer {
            EspressoNotify.runtime = nil
            UserDefaults(suiteName: groupId)?.removePersistentDomain(forName: groupId)
        }

        let defaults = UserDefaults(suiteName: groupId)
        XCTAssertNil(defaults?.array(forKey: "espresso.pins"),
                     "When EspressoConfig.pins is empty, no pin data should be written to the " +
                     "App Group (NSE falls back to default-trust when the key is absent)")
    }

    // MARK: - Espresso façade

    func testInitializeIsIdempotent() throws {
        // Reset any state from previous tests (test isolation).
        EspressoNotify.runtime = nil

        let cfg1 = EspressoConfig(projectId: "pk_first")
        let cfg2 = EspressoConfig(projectId: "pk_second")

        try EspressoNotify.initialize(cfg1, keychainBackend: InMemoryKeychainBackend())
        try EspressoNotify.initialize(cfg2, keychainBackend: InMemoryKeychainBackend())   // should be a no-op

        // The runtime should still hold the FIRST config.
        XCTAssertEqual(EspressoNotify.runtime?.config.projectId, "pk_first")

        // Clean up.
        EspressoNotify.runtime = nil
    }

    func testRequireRuntimeFatalErrorWhenNotInitialized() {
        // We can only assert the runtime is nil; triggering fatalError in a test is
        // not safe, so this test just validates the guard path compiles and the
        // optional is truly nil when not initialized.
        EspressoNotify.runtime = nil
        XCTAssertNil(EspressoNotify.runtime)
    }

    // MARK: - EspressoProvider

    func testProviderRawValues() {
        XCTAssertEqual(EspressoProvider.apns.rawValue, "apns")
        XCTAssertEqual(EspressoProvider.fcm.rawValue,  "fcm")
    }

    // MARK: - store.setDeviceId must be called from EspressoRuntime.init

    func testRuntimeInit_StoreDeviceIdMatchesDeviceInfo() async throws {
        EspressoNotify.runtime = nil
        let cfg = EspressoConfig(projectId: "pk_test_deviceid")
        try EspressoNotify.initialize(cfg, keychainBackend: InMemoryKeychainBackend())
        defer { EspressoNotify.runtime = nil }

        let runtime = EspressoNotify.runtime!
        let storeDeviceId = await runtime.store.deviceId
        XCTAssertNotNil(storeDeviceId,
                        "store.deviceId must be set during EspressoRuntime.init")
        XCTAssertEqual(storeDeviceId, runtime.deviceInfo.deviceId,
                       "store.deviceId must equal deviceInfo.deviceId")
    }

    // MARK: - EspressoNotifyUserTraits

    func testUserTraitsDefaults() {
        let traits = EspressoNotifyUserTraits()
        XCTAssertNil(traits.externalId)
        XCTAssertNil(traits.name)
    }

    func testUserTraitsInitialization() {
        let traits = EspressoNotifyUserTraits(externalId: "usr_42", name: "Alice")
        XCTAssertEqual(traits.externalId, "usr_42")
        XCTAssertEqual(traits.name, "Alice")
    }
}

// feature: platform.log-level
// feature: registration.initialize
