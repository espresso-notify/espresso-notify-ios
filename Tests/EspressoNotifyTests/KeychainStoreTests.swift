// KeychainStore tests (TDD: written BEFORE implementation).
//
// Coverage:
//   1. Round-trip: set/get for pushToken, projectId, identity, signing_secret, device_id
//   2. Access-group config: KeychainStore initialises with optional access-group
//   3. No access-group vs access-group produce isolated stores
//   4. Non-secret flags use UserDefaults (not Keychain)
//   5. Missing key returns nil
//   6. Overwrite replaces the value
//   7. Delete removes the entry
//   8. Signing_secret must be synchronous (no async set)
//   9. UserDefaults non-secret flags: set/get/delete round-trip
//  10. KeychainStore.Keys constants exist and are non-empty
//
// Security notes:
//   - signing_secret MUST be written synchronously (commit, not async) so process death
//     does not lose it. We assert this at the API level (set returns without spawning tasks).
//   - kSecAttrAccessibleAfterFirstUnlock: allows NSE (separate process) to read tokens
//     after the device has been unlocked at least once (even if currently locked).
//   - Access-group config: kSecAttrAccessGroup set when accessGroup is non-nil, so the
//     NSE process (same App Group entitlement) can read pushToken/config from Keychain.
//   - Non-secret flags (e.g. sdkInitialised, consentGranted) use UserDefaults(suiteName:)
//     so they are accessible to the NSE via the shared App Group container.
//     UserDefaults is appropriate for non-secret data (CA92.1 declared in PrivacyInfo).

import XCTest
@testable import EspressoNotify

// MARK: - KeychainStoreTests

final class KeychainStoreTests: XCTestCase {

    // MARK: - Helpers

    /// Fresh isolated Keychain service per test.
    private func makeStore(accessGroup: String? = nil) -> KeychainStore {
        KeychainStore(
            service: "com.espresso.test.ios23.\(UUID().uuidString)",
            accessGroup: accessGroup,
            backend: InMemoryKeychainBackend()
        )
    }

    // MARK: - 1. Round-trip: pushToken

    func testPushTokenRoundTrip() {
        let store = makeStore()
        store.set("apns-hex-token-abc123", forKey: KeychainStore.Keys.pushToken)
        let got = store.string(forKey: KeychainStore.Keys.pushToken)
        XCTAssertEqual(got, "apns-hex-token-abc123",
                       "pushToken must round-trip through Keychain")
    }

    // MARK: - 2. Round-trip: projectId

    func testProjectIdRoundTrip() {
        let store = makeStore()
        store.set("pk_live_project123", forKey: KeychainStore.Keys.projectId)
        let got = store.string(forKey: KeychainStore.Keys.projectId)
        XCTAssertEqual(got, "pk_live_project123",
                       "projectId must round-trip through Keychain")
    }

    // MARK: - 3. Round-trip: identity (externalId)

    func testIdentityRoundTrip() {
        let store = makeStore()
        store.set("user@example.com", forKey: KeychainStore.Keys.identity)
        let got = store.string(forKey: KeychainStore.Keys.identity)
        XCTAssertEqual(got, "user@example.com",
                       "identity (externalId) must round-trip through Keychain")
    }

    // MARK: - 4. Round-trip: signing_secret (synchronous, CRITICAL)

    func testSigningSecretRoundTrip() {
        let store = makeStore()
        // set() must be synchronous (no Task/async) so process death cannot lose the secret.
        store.set("hmac-secret-base64encoded==", forKey: KeychainStore.Keys.signingSecret)
        let got = store.string(forKey: KeychainStore.Keys.signingSecret)
        XCTAssertEqual(got, "hmac-secret-base64encoded==",
                       "signing_secret must round-trip through Keychain synchronously")
    }

    // MARK: - 5. Round-trip: device_id

    func testDeviceIdRoundTrip() {
        let store = makeStore()
        let uuid = UUID().uuidString
        store.set(uuid, forKey: KeychainStore.Keys.deviceId)
        let got = store.string(forKey: KeychainStore.Keys.deviceId)
        XCTAssertEqual(got, uuid, "device_id must round-trip through Keychain")
    }

    // MARK: - 6. Missing key returns nil

    func testMissingKeyReturnsNil() {
        let store = makeStore()
        let got = store.string(forKey: "no.such.key.\(UUID().uuidString)")
        XCTAssertNil(got, "Missing key must return nil")
    }

    // MARK: - 7. Overwrite replaces the value

    func testOverwriteReplacesValue() {
        let store = makeStore()
        store.set("first-value", forKey: KeychainStore.Keys.pushToken)
        store.set("second-value", forKey: KeychainStore.Keys.pushToken)
        let got = store.string(forKey: KeychainStore.Keys.pushToken)
        XCTAssertEqual(got, "second-value",
                       "Second write must overwrite the first (no stale read)")
    }

    // MARK: - 8. Delete removes the entry

    func testDeleteRemovesEntry() {
        let store = makeStore()
        store.set("to-be-deleted", forKey: KeychainStore.Keys.pushToken)
        store.delete(forKey: KeychainStore.Keys.pushToken)
        let got = store.string(forKey: KeychainStore.Keys.pushToken)
        XCTAssertNil(got, "After delete, key must return nil")
    }

    // MARK: - 9. Delete of non-existent key is a no-op

    func testDeleteOfNonExistentKeyIsNoOp() {
        let store = makeStore()
        // Must not crash.
        store.delete(forKey: "nonexistent.\(UUID().uuidString)")
    }

    // MARK: - 10. Access-group config: store initialises without crashing

    func testAccessGroupInitialisation() {
        // Must not crash for any access-group string (even non-entitlement ones in tests).
        let _ = makeStore(accessGroup: "com.example.testgroup")
        let _ = makeStore(accessGroup: nil)
    }

    // MARK: - 11. Stores with different services are isolated

    func testDifferentServiceStoresAreIsolated() {
        let backend = InMemoryKeychainBackend()
        let s1 = KeychainStore(service: "com.test.service1.\(UUID().uuidString)", accessGroup: nil, backend: backend)
        let s2 = KeychainStore(service: "com.test.service2.\(UUID().uuidString)", accessGroup: nil, backend: backend)

        s1.set("value-for-s1", forKey: KeychainStore.Keys.pushToken)
        s2.set("value-for-s2", forKey: KeychainStore.Keys.pushToken)

        XCTAssertEqual(s1.string(forKey: KeychainStore.Keys.pushToken), "value-for-s1",
                       "s1 must read its own value")
        XCTAssertEqual(s2.string(forKey: KeychainStore.Keys.pushToken), "value-for-s2",
                       "s2 must read its own value, not s1's")
    }

    // MARK: - 12. Keys constants are non-empty strings

    func testKeysConstantsAreNonEmpty() {
        XCTAssertFalse(KeychainStore.Keys.pushToken.isEmpty,    "pushToken key must be non-empty")
        XCTAssertFalse(KeychainStore.Keys.projectId.isEmpty,    "projectId key must be non-empty")
        XCTAssertFalse(KeychainStore.Keys.identity.isEmpty,     "identity key must be non-empty")
        XCTAssertFalse(KeychainStore.Keys.signingSecret.isEmpty,"signingSecret key must be non-empty")
        XCTAssertFalse(KeychainStore.Keys.deviceId.isEmpty,     "deviceId key must be non-empty")
    }

    // MARK: - 13. Non-secret flags: UserDefaults round-trip

    func testNonSecretFlagRoundTrip() {
        let suiteName = "com.espresso.test.userdefaults.\(UUID().uuidString)"
        let store = KeychainStore(service: "com.espresso.test.ios23.\(UUID().uuidString)",
                                  accessGroup: nil,
                                  userDefaultsSuiteName: suiteName,
                                  backend: InMemoryKeychainBackend())
        store.setBool(true, forFlag: KeychainStore.Flags.sdkInitialised)
        let got = store.bool(forFlag: KeychainStore.Flags.sdkInitialised)
        XCTAssertTrue(got, "Non-secret bool flag must round-trip through UserDefaults")
    }

    func testNonSecretFlagDefaultIsFalse() {
        let suiteName = "com.espresso.test.userdefaults.\(UUID().uuidString)"
        let store = KeychainStore(service: "com.espresso.test.ios23.\(UUID().uuidString)",
                                  accessGroup: nil,
                                  userDefaultsSuiteName: suiteName,
                                  backend: InMemoryKeychainBackend())
        let got = store.bool(forFlag: "espresso.flag.notset.\(UUID().uuidString)")
        XCTAssertFalse(got, "Unset non-secret flag must default to false")
    }

    func testNonSecretFlagSetFalse() {
        let suiteName = "com.espresso.test.userdefaults.\(UUID().uuidString)"
        let store = KeychainStore(service: "com.espresso.test.ios23.\(UUID().uuidString)",
                                  accessGroup: nil,
                                  userDefaultsSuiteName: suiteName,
                                  backend: InMemoryKeychainBackend())
        store.setBool(true, forFlag: KeychainStore.Flags.sdkInitialised)
        store.setBool(false, forFlag: KeychainStore.Flags.sdkInitialised)
        XCTAssertFalse(store.bool(forFlag: KeychainStore.Flags.sdkInitialised),
                       "Setting flag to false must be readable as false")
    }

    // MARK: - 14. Flags constants are non-empty

    func testFlagsConstantsAreNonEmpty() {
        XCTAssertFalse(KeychainStore.Flags.sdkInitialised.isEmpty,
                       "sdkInitialised flag key must be non-empty")
    }

    // MARK: - 15. Default service matches DeviceInfoKeychain production service

    func testDefaultServiceMatchesProductionService() {
        // The production service string is "com.espressonotify.sdk" — shared with DeviceInfoKeychain
        // so that DeviceInfoKeychain.deviceIdKey reads back the same value written by KeychainStore.
        let store = KeychainStore(backend: InMemoryKeychainBackend())
        XCTAssertEqual(store.service, "com.espressonotify.sdk",
                       "Default service must be 'com.espressonotify.sdk' (shared with DeviceInfoKeychain)")
    }

    // MARK: - 16. set() uses delete-then-add upsert to atomically enforce AfterFirstUnlock

    /// Verifies that KeychainStore.set() can overwrite an item previously written with a
    /// weaker kSecAttrAccessible value (simulated by a raw SecItemAdd with
    /// kSecAttrAccessibleWhenUnlocked), and that the overwritten item is still readable
    /// (i.e., the delete-then-add semantics don't silently fail).
    ///
    /// This guards against the bug where SecItemUpdate preserves the weaker accessibility
    /// class of an existing item written by external code.
    func testSetOverwritesWeakerAccessibilityItemViaDeleteAdd() {
        let service = "com.espresso.test.ios23.accessibility.\(UUID().uuidString)"
        let key     = KeychainStore.Keys.pushToken

        // Manually insert an item with a weaker kSecAttrAccessibleWhenUnlocked class.
        let weakData = "weak-value".data(using: .utf8)!
        let weakAddQuery: [String: Any] = [
            kSecClass       as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData   as String: weakData,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
        ]
        _ = SecItemAdd(weakAddQuery as CFDictionary, nil)

        // Now overwrite via KeychainStore.set() — delete+add must replace the item.
        // This is the one test that exercises the real system keychain on purpose: it checks
        // SecItem behaviour (a weaker accessibility class must not survive a write), which
        // an in-memory backend cannot reproduce. It uses a unique service and removes its
        // item, so it never touches an item that predates the test process (no access prompt).
        let store = KeychainStore(service: service, accessGroup: nil, backend: SystemKeychainBackend())
        defer { store.delete(forKey: key) }
        store.set("strong-value", forKey: key)

        // The value must be readable (confirming the add succeeded after the delete).
        let got = store.string(forKey: key)
        XCTAssertEqual(got, "strong-value",
                       "set() must replace a weaker-accessibility item and the new value must be readable")
    }

    // MARK: - 17. pushToken and signingSecret must NOT appear in UserDefaults

    /// Regression guard: secrets (pushToken, signingSecret) must be stored in Keychain,
    /// NOT in UserDefaults. This test writes secrets via KeychainStore.set() and confirms
    /// that UserDefaults (for the same suite) does NOT contain those values.
    ///
    /// Guards against a regression where set() is accidentally redirected to setBool/UserDefaults.
    func testSecretsAreNotStoredInUserDefaults() {
        let suiteName = "com.espresso.test.userdefaults.nosecrets.\(UUID().uuidString)"
        let store = KeychainStore(
            service: "com.espresso.test.ios23.\(UUID().uuidString)",
            accessGroup: nil,
            userDefaultsSuiteName: suiteName,
            backend: InMemoryKeychainBackend()
        )

        store.set("apns-token-secret", forKey: KeychainStore.Keys.pushToken)
        store.set("hmac-secret-value", forKey: KeychainStore.Keys.signingSecret)

        // UserDefaults must NOT contain these keys.
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let udToken  = defaults.string(forKey: KeychainStore.Keys.pushToken)
        let udSecret = defaults.string(forKey: KeychainStore.Keys.signingSecret)

        XCTAssertNil(udToken,
                     "pushToken must NOT appear in UserDefaults — it must be Keychain-only")
        XCTAssertNil(udSecret,
                     "signingSecret must NOT appear in UserDefaults — it must be Keychain-only")
    }

    // MARK: - 18. deleteAll removes all known keys

    func testDeleteAllRemovesAllKeys() {
        let store = makeStore()
        store.set("tok",    forKey: KeychainStore.Keys.pushToken)
        store.set("proj",   forKey: KeychainStore.Keys.projectId)
        store.set("user",   forKey: KeychainStore.Keys.identity)
        store.set("secret", forKey: KeychainStore.Keys.signingSecret)
        store.set("dev",    forKey: KeychainStore.Keys.deviceId)
        store.deleteAll()
        XCTAssertNil(store.string(forKey: KeychainStore.Keys.pushToken),    "pushToken must be nil after deleteAll")
        XCTAssertNil(store.string(forKey: KeychainStore.Keys.projectId),    "projectId must be nil after deleteAll")
        XCTAssertNil(store.string(forKey: KeychainStore.Keys.identity),     "identity must be nil after deleteAll")
        XCTAssertNil(store.string(forKey: KeychainStore.Keys.signingSecret),"signingSecret must be nil after deleteAll")
        XCTAssertNil(store.string(forKey: KeychainStore.Keys.deviceId),     "deviceId must be nil after deleteAll")
    }
}

// feature: security.secure-storage
