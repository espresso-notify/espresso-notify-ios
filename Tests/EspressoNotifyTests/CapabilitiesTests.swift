// `EspressoNotify.capabilities()`: the report shares its keys with Android and never leaks a secret.

import XCTest
import UserNotifications
@testable @_spi(Teardown) import EspressoNotify

private final class CapabilitiesFakeCenter: NotificationCenterSeam, @unchecked Sendable {
    private let lock = NSLock()
    private var delegate: AnyObject?
    var currentDelegate: AnyObject? { lock.withLock { delegate } }
    func setDelegate(_ delegate: (any UNUserNotificationCenterDelegate)?) { lock.withLock { self.delegate = delegate } }
}

private struct CapabilitiesFakeAttest: AppAttestServicing {
    let isSupported: Bool
    func generateKey() async throws -> String { "" }
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data { Data() }
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data { Data() }
}

final class CapabilitiesTests: XCTestCase {

    private let projectKey = "pk_test_abc123"
    private let groupId = "group.com.example.capabilities"

    override func setUp() async throws { await EspressoNotify.destroy() }
    override func tearDown() async throws { await EspressoNotify.destroy() }

    private func start(_ config: EspressoConfig? = nil, attest: Bool = false) throws {
        try EspressoNotify.initialize(config ?? EspressoConfig(projectId: projectKey),
                                      keychainBackend: InMemoryKeychainBackend(),
                                      appAttestService: CapabilitiesFakeAttest(isSupported: attest))
    }

    // feature: platform.capabilities
    func testBeforeInitializeReportsNotInitializedWithoutThrowing() {
        let caps = EspressoNotify.capabilities()
        XCTAssertFalse(caps.initialized)
        XCTAssertEqual(caps.provider, .apns)
        XCTAssertFalse(caps.autoTrack)
        XCTAssertFalse(caps.requireConsent)
        XCTAssertFalse(caps.consentGiven)
        XCTAssertEqual(caps.logLevel, .error)
        XCTAssertFalse(caps.signingEnabled)
        XCTAssertFalse(caps.appGroupConfigured)
        XCTAssertFalse(caps.handleDeepLinks)
        XCTAssertFalse(caps.delegateInstalled)
        XCTAssertFalse(caps.attestationAvailable)
        XCTAssertEqual(caps.sdkVersion, EspressoNotify.version)
        XCTAssertEqual(caps.dictionary["initialized"] as? Bool, false)
    }

    // feature: platform.capabilities
    func testAfterInitializeReflectsTheConfiguration() throws {
        try start(EspressoConfig(projectId: projectKey, autoTrack: false, provider: .fcm, logLevel: .verbose,
                                 appGroupId: groupId, signingEnabled: true, handleDeepLinks: true), attest: true)
        let caps = EspressoNotify.capabilities()
        XCTAssertTrue(caps.initialized)
        XCTAssertEqual(caps.provider, .fcm)
        XCTAssertFalse(caps.autoTrack)
        XCTAssertEqual(caps.logLevel, .verbose)
        XCTAssertTrue(caps.signingEnabled)
        XCTAssertTrue(caps.appGroupConfigured)
        XCTAssertTrue(caps.handleDeepLinks)
        XCTAssertTrue(caps.attestationAvailable)
        XCTAssertEqual(caps.dictionary["provider"] as? String, "FCM")
        XCTAssertEqual(caps.dictionary["logLevel"] as? String, "VERBOSE")
        XCTAssertEqual(caps.dictionary["sdkVersion"] as? String, EspressoNotify.version)
    }

    // feature: platform.capabilities
    func testDefaultsAfterInitialize() throws {
        try start()
        let caps = EspressoNotify.capabilities()
        XCTAssertTrue(caps.initialized)
        XCTAssertEqual(caps.provider, .apns)
        XCTAssertTrue(caps.autoTrack)
        XCTAssertFalse(caps.appGroupConfigured)
        XCTAssertFalse(caps.handleDeepLinks)
        XCTAssertFalse(caps.delegateInstalled)
        XCTAssertFalse(caps.attestationAvailable, "no App Attest support and no signing")
    }

    // feature: platform.capabilities
    func testConsentCombinations() async throws {
        try start(EspressoConfig(projectId: projectKey, requireConsent: false))
        XCTAssertFalse(EspressoNotify.capabilities().requireConsent)
        XCTAssertFalse(EspressoNotify.capabilities().consentGiven)
        await EspressoNotify.destroy()

        try start(EspressoConfig(projectId: projectKey, requireConsent: true))
        var caps = EspressoNotify.capabilities()
        XCTAssertTrue(caps.requireConsent)
        XCTAssertFalse(caps.consentGiven)
        await EspressoNotify.setConsentGiven(true)
        caps = EspressoNotify.capabilities()
        XCTAssertTrue(caps.requireConsent)
        XCTAssertTrue(caps.consentGiven)
        await EspressoNotify.setConsentGiven(false)
        XCTAssertFalse(EspressoNotify.capabilities().consentGiven)
    }

    // feature: platform.capabilities
    func testAttestationNeedsSupportAndSigning() throws {
        try start(EspressoConfig(projectId: projectKey, signingEnabled: false), attest: true)
        XCTAssertFalse(EspressoNotify.capabilities().attestationAvailable, "attest() needs signing")
    }

    // feature: platform.capabilities
    func testDelegateInstalledFollowsTheCenter() async throws {
        try start()
        let runtime = try XCTUnwrap(EspressoNotify.runtime)
        let center = CapabilitiesFakeCenter()
        runtime.notificationDelegate.setup(center: center)
        XCTAssertTrue(EspressoNotify.capabilities().delegateInstalled)
        class Host: NSObject, UNUserNotificationCenterDelegate {}
        let host = Host()
        center.setDelegate(host)
        XCTAssertFalse(EspressoNotify.capabilities().delegateInstalled, "the host replaced it")
        center.setDelegate(runtime.notificationDelegate)
        XCTAssertTrue(EspressoNotify.capabilities().delegateInstalled)
        await EspressoNotify.destroy()
        XCTAssertFalse(EspressoNotify.capabilities().delegateInstalled)
    }

    // feature: platform.capabilities
    func testNoProjectKeyOrAppGroupInTheOutput() throws {
        try start(EspressoConfig(projectId: projectKey, appGroupId: groupId))
        let caps = EspressoNotify.capabilities()
        let text = String(describing: caps) + String(describing: caps.dictionary)
        XCTAssertFalse(text.contains(projectKey), "the project key must not appear")
        XCTAssertFalse(text.contains("pk_"), "no key-shaped value")
        XCTAssertFalse(text.contains(groupId), "the App Group id must not appear")
        for value in caps.dictionary.values {
            XCTAssertTrue(value is Bool || value is String)
        }
    }

    // feature: platform.capabilities
    func testKeysContainTheSharedSet() throws {
        let shared = try ParityConstants.capabilityKeys()
        XCTAssertEqual(shared.count, 9)
        XCTAssertTrue(Set(shared).isSubset(of: Set(EspressoNotify.capabilities().dictionary.keys)), "before initialize")
        try start()
        XCTAssertTrue(Set(shared).isSubset(of: Set(EspressoNotify.capabilities().dictionary.keys)), "after initialize")
        let own: Set<String> = ["appGroupConfigured", "handleDeepLinks", "delegateInstalled", "attestationAvailable"]
        XCTAssertTrue(own.isSubset(of: Set(EspressoNotify.capabilities().dictionary.keys)))
    }

    // feature: platform.capabilities
    func testReportIsSendable() {
        let caps: EspressoCapabilities = EspressoNotify.capabilities()
        let _: any Sendable = caps
    }
}
