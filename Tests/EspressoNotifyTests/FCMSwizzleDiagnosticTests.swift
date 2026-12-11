// FCMSwizzleDiagnostic: XCTest suite.
//
// The diagnostic is a pure, Firebase-free function that stays in the core package
// (NotificationCapabilities uses it); its tests stay with it. The bridge tests
// moved to sdk-ios-fcm/Tests/EspressoNotifyFCMTests/FCMBridgeTests.swift.

import XCTest
@testable import EspressoNotify

// MARK: - FCMSwizzleDiagnosticTests

final class FCMSwizzleDiagnosticTests: XCTestCase {

    // MARK: Diagnostic logic (pure function, no Firebase needed)

    func testDiagnosticNilWhenSwizzleDisabled_ProxyEnabled() {
        // swizzle=false means Espresso is NOT swizzling; no conflict possible
        let msg = FCMSwizzleDiagnostic.check(espressoSwizzleEnabled: false, firebaseProxyEnabled: true)
        XCTAssertNil(msg,
            "No conflict when Espresso swizzle is disabled — proxy=true is fine without our swizzle")
    }

    func testDiagnosticNilWhenSwizzleEnabled_ProxyDisabled() {
        // swizzle=true but proxy=false → user followed the recommended setup; no conflict
        let msg = FCMSwizzleDiagnostic.check(espressoSwizzleEnabled: true, firebaseProxyEnabled: false)
        XCTAssertNil(msg,
            "No conflict when FirebaseAppDelegateProxyEnabled=NO (the recommended setup)")
    }

    func testDiagnosticNilWhenBothDisabled() {
        let msg = FCMSwizzleDiagnostic.check(espressoSwizzleEnabled: false, firebaseProxyEnabled: false)
        XCTAssertNil(msg,
            "No conflict when both swizzle and proxy are off")
    }

    func testDiagnosticNonNilWhenBothEnabled() {
        // Both active → conflict detected
        let msg = FCMSwizzleDiagnostic.check(espressoSwizzleEnabled: true, firebaseProxyEnabled: true)
        XCTAssertNotNil(msg,
            "Conflict must be reported when both Espresso swizzle and Firebase proxy are active")
    }

    func testDiagnosticMessageContainsMitigationHint() throws {
        let msg = FCMSwizzleDiagnostic.check(espressoSwizzleEnabled: true, firebaseProxyEnabled: true)
        let message = try XCTUnwrap(msg, "Diagnostic should be non-nil")
        // Message must mention the plist key or a mitigation
        let mentionsPlist = message.contains("FirebaseAppDelegateProxyEnabled")
        let mentionsDisable = message.lowercased().contains("no") || message.lowercased().contains("disable") || message.lowercased().contains("false")
        XCTAssertTrue(mentionsPlist || mentionsDisable,
            "Diagnostic message must reference FirebaseAppDelegateProxyEnabled or its mitigation. Got: \(message)")
    }

    func testDiagnosticMessageIsNonEmpty() throws {
        let msg = FCMSwizzleDiagnostic.check(espressoSwizzleEnabled: true, firebaseProxyEnabled: true)
        let message = try XCTUnwrap(msg)
        XCTAssertFalse(message.isEmpty, "Diagnostic message must not be empty")
    }

    // MARK: Bundle-based diagnostic (reads Info.plist)

    func testDiagnosticFromBundleReturnsNilOnTestHost() {
        // On the macOS test host, FirebaseAppDelegateProxyEnabled is not in Info.plist,
        // so the default (true in Firebase's logic) combined with swizzle=false → nil
        // (Espresso swizzle is off by default in tests).
        let msg = FCMSwizzleDiagnostic.checkFromBundle(espressoSwizzleEnabled: false)
        XCTAssertNil(msg, "No conflict when Espresso swizzle is disabled (default)")
    }
}

// feature: integration.coexistence
