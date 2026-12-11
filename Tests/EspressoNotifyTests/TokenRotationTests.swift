// When the push token changes the SDK registers the new one with the
// device id, versions, time zone, locale and signing key, identifies the stored user on it, and
// does so even if releasing the old token fails; a rotation across launches is seen too.
//
//   - in a session: release old, register new, identify the user, record `subscription`, in order
//   - the old token's release answering 404 or 500 still registers and identifies the new one
//   - across launches: the stored token and user come back from the Keychain and the rotation is seen
//   - the user and the token stay on the device (the release is not a logout)
//   - a register that fails: no identify, no event, the old token stays the stored one, next callback retries
//   - an identify that fails does not stop the event or raise; the device stays registered
//   - no user: no identify; the same token: no rotation; registered body keys match the contract
//   - the signing key travels with the new registration
//   - a rotation that meets an expired stored token asks the provider once and identifies again once
//   - the same without a provider: the error reaches onError and the device stays registered
//   - a logout while the new token registers: the user who left is not identified on the new token
//   - another user identified while the new token registers: that user goes on the new token, never the previous one
//
// Bodies are read against the generated fixtures register_request.json and error_404_unknown_device.json.

import XCTest
@testable import EspressoNotify

final class TokenRotationTests: XCTestCase {

    private var fixture: [String: Any] = [:]
    private var oldToken: String { fixture["pushToken"] as! String }
    private let newToken = "ffff" + String(repeating: "ab12", count: 20)
    private let jwt = "eyJhbGciOiJFUzI1NiIsImtpZCI6ImswMSJ9.eyJzdWIiOiJ1c2VyLTEwMDEifQ.c2lnbmF0dXJl"
    private var externalId: String { (fixture["user"] as! [String: Any])["external_id"] as! String }

    override func setUpWithError() throws {
        try super.setUpWithError()
        fixture = try ContractFixtures.object("register_request.json")
    }

    private func dir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_rotation_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private var info: DeviceInfo {
        DeviceInfo(deviceId: fixture["device_id"] as! String, appVersion: fixture["app_version"] as? String,
                   osVersion: fixture["os_version"] as! String, timezone: fixture["timezone"] as! String,
                   locale: fixture["language"] as! String)
    }

    private struct Rig {
        let transport: ScriptedTransport
        let store: EspressoStore
        let keychain: KeychainStore
        let observer: TokenRefreshObserver
        let errors: ErrorLog
    }

    final class ErrorLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Error] = []
        func add(_ error: Error) { lock.withLock { items.append(error) } }
        var count: Int { lock.withLock { items.count } }
    }

    /// A launch: a store restoring from `keychain`, devices and the observer on top of `transport`.
    private func launch(keychain: KeychainStore, transport: ScriptedTransport = ScriptedTransport(),
                        retry: RetryPolicy = .none, signer: (any SigningKeyProviding)? = nil,
                        identityTokenProvider: (@Sendable (String) async throws -> String)? = nil) throws -> Rig {
        let store = EspressoStore(transport: transport, container: try dir(), deviceId: info.deviceId, keychainStore: keychain)
        let renewal = IdentityTokenRenewal.make(provider: identityTokenProvider, store: store, keychainStore: keychain)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info,
                                            keychainStore: keychain, signer: signer, retry: retry,
                                            identityTokens: renewal)
        let errors = ErrorLog()
        let observer = TokenRefreshObserver(devices: devices, store: store, deviceId: info.deviceId,
                                            onError: { errors.add($0) })
        return Rig(transport: transport, store: store, keychain: keychain, observer: observer, errors: errors)
    }

    private func keychain() -> KeychainStore {
        KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: InMemoryKeychainBackend())
    }

    /// Launch 1: the device is registered with `oldToken` and the user is identified with a token.
    private func firstLaunch(_ kc: KeychainStore) async throws {
        let rig = try launch(keychain: kc)
        try await rig.observer.devices.register(token: oldToken)
        try await rig.observer.devices.identify(externalId: externalId, identityToken: jwt)
    }

    private func body(_ call: ScriptedTransport.Call) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(call.request.body)) as? [String: Any])
    }

    /// Waits for the `subscription` event, the last step of a rotation (other lifecycle events may come first).
    private func waitForSubscription(_ transport: ScriptedTransport) async throws {
        for _ in 0..<300 {
            if try transport.calls(to: "/v1/devices/lifecycle").contains(where: { try body($0)["kind"] as? String == "subscription" }) {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("no subscription event")
    }

    private func waitForLifecycle(_ transport: ScriptedTransport) async throws {
        for _ in 0..<300 {
            if !transport.calls(to: "/v1/devices/lifecycle").isEmpty { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }


    func testTR11_aLogoutDuringTheRotationIdentifiesNobodyOnTheNewToken() async throws {
        let rig = try launch(keychain: keychain())
        try await rig.observer.devices.register(token: oldToken)
        try await rig.observer.devices.identify(externalId: externalId, identityToken: jwt)
        let devices = rig.observer.devices
        let old = oldToken
        rig.transport.whileAnswering("/v1/devices/register") { try? await devices.unregister(token: old) }
        let before = rig.transport.calls.count

        await rig.observer.onApnsToken(newToken)
        try await waitForSubscription(rig.transport)

        let after = Array(rig.transport.calls.dropFirst(before))
        XCTAssertFalse(after.contains { $0.request.path == "/v1/devices/identify" }, "the user who left is not identified again")
        for call in after {
            let text = String(data: call.request.body ?? Data(), encoding: .utf8) ?? ""
            XCTAssertFalse(text.contains(jwt), "no call after the logout carries the token of the user who left (\(call.request.path))")
        }
    }

    func testTR12_anotherUserIdentifiedDuringTheRotationGoesOnTheNewToken() async throws {
        let rig = try launch(keychain: keychain())
        try await rig.observer.devices.register(token: oldToken)
        try await rig.observer.devices.identify(externalId: externalId, identityToken: jwt)
        let devices = rig.observer.devices
        let otherJwt = "eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ1c2VyLWIifQ.b3RoZXI"
        rig.transport.whileAnswering("/v1/devices/register") {
            try? await devices.identify(externalId: "user-b", identityToken: otherJwt)
        }

        await rig.observer.onApnsToken(newToken)
        try await waitForSubscription(rig.transport)

        let identified = try body(try rig.transport.call("/v1/devices/identify", -1))
        XCTAssertEqual(identified["pushToken"] as? String, newToken)
        XCTAssertEqual((identified["user"] as? [String: Any])?["external_id"] as? String, "user-b")
        XCTAssertEqual(identified["identity_token"] as? String, otherJwt)
    }


    func testTR1_aRotationInASessionReleasesRegistersIdentifiesAndRecords() async throws {
        let kc = keychain()
        let rig = try launch(keychain: kc)
        try await rig.observer.devices.register(token: oldToken)
        try await rig.observer.devices.identify(externalId: externalId, identityToken: jwt)
        let before = rig.transport.calls.count

        await rig.observer.onApnsToken(newToken)
        try await waitForLifecycle(rig.transport)

        let steps = Array(rig.transport.paths.dropFirst(before))
        XCTAssertEqual(steps, ["/v1/devices/unregister", "/v1/devices/register", "/v1/devices/identify",
                               "/v1/devices/lifecycle"])

        let release = try body(try rig.transport.call("/v1/devices/unregister"))
        XCTAssertEqual(release["pushToken"] as? String, oldToken)

        let registered = try body(try rig.transport.call("/v1/devices/register", -1))
        XCTAssertEqual(registered["pushToken"] as? String, newToken)
        XCTAssertEqual(registered["device_id"] as? String, fixture["device_id"] as? String)
        XCTAssertEqual(registered["app_version"] as? String, fixture["app_version"] as? String)
        XCTAssertEqual(registered["os_version"] as? String, fixture["os_version"] as? String)
        XCTAssertEqual(registered["timezone"] as? String, fixture["timezone"] as? String)
        XCTAssertNil(registered["language"], "the rotation never writes the language of the device as the explicit language")
        XCTAssertEqual((registered["metadata"] as? [String: Any])?["locale"] as? String, fixture["language"] as? String)
        XCTAssertEqual(registered["sdk"] as? String, "ios-native")

        let identified = try body(try rig.transport.call("/v1/devices/identify", -1))
        XCTAssertEqual(identified["pushToken"] as? String, newToken, "the user goes on the new token")
        XCTAssertEqual((identified["user"] as? [String: Any])?["external_id"] as? String, externalId)
        XCTAssertEqual(identified["identity_token"] as? String, jwt)

        let event = try body(try rig.transport.call("/v1/devices/lifecycle"))
        XCTAssertEqual(event["kind"] as? String, "subscription")
        XCTAssertEqual(event["from"] as? String, oldToken)
        XCTAssertEqual(event["to"] as? String, newToken)

        let stored = await rig.store.lastToken
        XCTAssertEqual(stored, newToken)
        XCTAssertEqual(kc.string(forKey: KeychainStore.Keys.pushToken), newToken)
    }


    func testTR2_aFailedReleaseOfTheOldTokenDoesNotStopTheRotation() async throws {
        let notFound = try ContractFixtures.errorAnswer("error_404_unknown_device.json")
        let failures: [(String, Result<Int, Error>)] = [
            ("404", httpFailure(notFound.status, code: notFound.bodyObject["code"] as? String,
                                path: "/v1/devices/unregister")),
            ("500", httpFailure(500, path: "/v1/devices/unregister")),
            ("offline", .failure(EspressoNotifyError.transport(URLError(.notConnectedToInternet)))),
        ]
        for (label, failure) in failures {
            let kc = keychain()
            try await firstLaunch(kc)
            let transport = ScriptedTransport()
            transport.script("/v1/devices/unregister", [failure])
            let rig = try launch(keychain: kc, transport: transport)

            await rig.observer.onApnsToken(newToken)

            XCTAssertEqual(transport.calls(to: "/v1/devices/register").count, 1, label)
            XCTAssertEqual(try body(try transport.call("/v1/devices/register"))["pushToken"] as? String, newToken, label)
            XCTAssertEqual(transport.calls(to: "/v1/devices/identify").count, 1, label)
            XCTAssertEqual(try body(try transport.call("/v1/devices/identify"))["pushToken"] as? String, newToken, label)
            let stored = await rig.store.lastToken
            XCTAssertEqual(stored, newToken, label)
        }
    }


    func testTR3_aRotationAcrossLaunchesIsSeenAndTheStoredUserIsIdentified() async throws {
        let kc = keychain()
        try await firstLaunch(kc)

        // Launch 2: nothing in memory; the Keychain has the token, the user and the token.
        let rig = try launch(keychain: kc)
        let restored = await rig.store.lastToken
        XCTAssertEqual(restored, oldToken)

        await rig.observer.onApnsToken(newToken)

        XCTAssertEqual(Array(rig.transport.paths.prefix(3)),
                       ["/v1/devices/unregister", "/v1/devices/register", "/v1/devices/identify"])
        let identified = try body(try rig.transport.call("/v1/devices/identify"))
        XCTAssertEqual(identified["pushToken"] as? String, newToken)
        XCTAssertEqual((identified["user"] as? [String: Any])?["external_id"] as? String, externalId)
        XCTAssertEqual(identified["identity_token"] as? String, jwt)
        XCTAssertEqual(kc.string(forKey: KeychainStore.Keys.pushToken), newToken)

        // Launch 3 sees the new token as the stored one: the same token again is no rotation.
        let third = try launch(keychain: kc)
        await third.observer.onApnsToken(newToken)
        XCTAssertEqual(third.transport.paths, ["/v1/devices/register"])
    }


    private final class AskedFor: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String] = []
        func add(_ id: String) { lock.withLock { ids.append(id) } }
        var all: [String] { lock.withLock { ids } }
    }

    private let renewedJWT = "eyJhbGciOiJFUzI1NiIsImtpZCI6ImswMSJ9.eyJzdWIiOiJ1c2VyLTEwMDEiLCJleHAiOjk5OTk5OTk5OTl9.cmVuZXdlZA"

    private func expired() -> Result<Int, Error> {
        httpFailure(401, code: "identity_token_expired", path: "/v1/devices/identify")
    }

    func testTR9_aRotationThatMeetsAnExpiredStoredTokenRenewsItOnce() async throws {
        let kc = keychain()
        try await firstLaunch(kc)
        let transport = ScriptedTransport()
        transport.script("/v1/devices/identify", [expired()])
        let asked = AskedFor()
        let renewed = renewedJWT
        let rig = try launch(keychain: kc, transport: transport, identityTokenProvider: { id in
            asked.add(id)
            return renewed
        })

        await rig.observer.onApnsToken(newToken)

        XCTAssertEqual(asked.all, [externalId], "the provider is asked once, for the stored user")
        let identifies = transport.calls(to: "/v1/devices/identify")
        XCTAssertEqual(identifies.count, 2, "the stored token, then one repeat")
        XCTAssertEqual(try body(identifies[0])["identity_token"] as? String, jwt, "the first identify sends the stored token")
        XCTAssertEqual(try body(identifies[1])["identity_token"] as? String, renewedJWT, "the repeat sends the renewed token")
        XCTAssertEqual(try body(identifies[1])["pushToken"] as? String, newToken)
        XCTAssertEqual(rig.errors.count, 0, "the rotation went through")
        XCTAssertEqual(kc.string(forKey: KeychainStore.Keys.identityToken), renewedJWT, "and the renewed token is the one kept")
        try await waitForLifecycle(transport)
        let event = try body(try transport.call("/v1/devices/lifecycle"))
        XCTAssertEqual(event["kind"] as? String, "subscription")
    }

    func testTR10_withoutAProviderAnExpiredStoredTokenIsReportedAndTheDeviceStaysRegistered() async throws {
        let kc = keychain()
        try await firstLaunch(kc)
        let transport = ScriptedTransport()
        transport.script("/v1/devices/identify", [expired()])
        let rig = try launch(keychain: kc, transport: transport)

        await rig.observer.onApnsToken(newToken)

        XCTAssertEqual(transport.calls(to: "/v1/devices/identify").count, 1, "no repeat without a provider")
        XCTAssertEqual(rig.errors.count, 1)
        let stored = await rig.store.lastToken
        XCTAssertEqual(stored, newToken, "the device is registered on the new push token")
        XCTAssertEqual(kc.string(forKey: KeychainStore.Keys.identityToken), jwt, "the stored token is not touched")
    }


    func testTR4_theReleaseIsNotALogout() async throws {
        let kc = keychain()
        try await firstLaunch(kc)
        let rig = try launch(keychain: kc)

        await rig.observer.onApnsToken(newToken)

        let user = await rig.store.externalId
        let kept = await rig.store.identityToken
        XCTAssertEqual(user, externalId)
        XCTAssertEqual(kept, jwt)
        XCTAssertEqual(kc.string(forKey: KeychainStore.Keys.identity), externalId)
        XCTAssertEqual(kc.string(forKey: KeychainStore.Keys.identityToken), jwt)
    }


    func testTR5_aRegisterThatFailsStopsTheRotationAndIsTriedAgainOnTheNextCallback() async throws {
        let kc = keychain()
        try await firstLaunch(kc)
        let transport = ScriptedTransport()
        transport.script("/v1/devices/register", [httpFailure(500)])
        let rig = try launch(keychain: kc, transport: transport)

        await rig.observer.onApnsToken(newToken)

        XCTAssertEqual(transport.calls(to: "/v1/devices/identify").count, 0, "nothing to identify on a token the server lacks")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(transport.calls(to: "/v1/devices/lifecycle").count, 0, "no event for a token the server lacks")
        XCTAssertEqual(rig.errors.count, 1)
        let stored = await rig.store.lastToken
        XCTAssertEqual(stored, oldToken, "the old token stays the stored one")
        XCTAssertEqual(kc.string(forKey: KeychainStore.Keys.pushToken), oldToken)

        await rig.observer.onApnsToken(newToken)    // the next delivery of the same token

        XCTAssertEqual(transport.calls(to: "/v1/devices/register").count, 2)
        XCTAssertEqual(transport.calls(to: "/v1/devices/identify").count, 1)
        let after = await rig.store.lastToken
        XCTAssertEqual(after, newToken)
    }

    func testTR5b_aRegisterThatFailsThenPassesInsideTheRetryNeedsNoSecondCallback() async throws {
        let kc = keychain()
        try await firstLaunch(kc)
        let transport = ScriptedTransport()
        transport.script("/v1/devices/register", [httpFailure(503), httpFailure(503)])
        let rig = try launch(keychain: kc, transport: transport,
                             retry: RetryPolicy(maxAttempts: 5, sleep: { _ in }, random: { 0 }))

        await rig.observer.onApnsToken(newToken)

        XCTAssertEqual(transport.calls(to: "/v1/devices/register").count, 3)
        XCTAssertEqual(transport.calls(to: "/v1/devices/identify").count, 1)
        XCTAssertEqual(rig.errors.count, 0)
    }


    func testTR6_anIdentifyThatFailsDoesNotStopTheEventOrTheRegistration() async throws {
        let kc = keychain()
        try await firstLaunch(kc)
        let transport = ScriptedTransport()
        transport.script("/v1/devices/identify", [httpFailure(500, path: "/v1/devices/identify")])
        let rig = try launch(keychain: kc, transport: transport)

        await rig.observer.onApnsToken(newToken)
        try await waitForLifecycle(transport)

        XCTAssertEqual(rig.errors.count, 1)
        XCTAssertEqual(transport.calls(to: "/v1/devices/lifecycle").count, 1)
        let stored = await rig.store.lastToken
        XCTAssertEqual(stored, newToken)
    }


    func testTR7_withoutAUserNothingIsIdentifiedAndTheSameTokenIsNoRotation() async throws {
        let kc = keychain()
        let first = try launch(keychain: kc)
        try await first.observer.devices.register(token: oldToken)

        let rig = try launch(keychain: kc)
        await rig.observer.onApnsToken(newToken)
        XCTAssertEqual(rig.transport.calls(to: "/v1/devices/identify").count, 0, "no user, no identify")

        let same = try launch(keychain: kc)
        await same.observer.onApnsToken(newToken)
        XCTAssertEqual(same.transport.paths, ["/v1/devices/register"], "same token: a register, no release, no event")
    }


    func testTR8_theSigningKeyTravelsWithTheNewRegistration() async throws {
        let kc = keychain()
        try await firstLaunch(kc)
        let fixtureKey = fixture["signing_public_key"] as! String
        let rig = try launch(keychain: kc, signer: FakeSigningKey(key: fixtureKey))

        await rig.observer.onApnsToken(newToken)

        let registered = try body(try rig.transport.call("/v1/devices/register"))
        XCTAssertEqual(registered["signing_key_type"] as? String, fixture["signing_key_type"] as? String)
        XCTAssertEqual(registered["signing_public_key"] as? String, fixtureKey)
    }
}

/// A signing key that is not in the Keychain: the public key of the contract fixture.
private struct FakeSigningKey: SigningKeyProviding {
    let key: String
    func getPublicKeyBase64() throws -> String { key }
}

// feature: registration.token-rotation
