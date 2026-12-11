// Tests of the identity token, of a forget that the server answers with 404, of the
// public enableSDK() and of an erase that leaves nothing on the device.
//
//   - register with a user and a token: the contract fixture's fields plus `identity_token`.
//   - register without a token, with an empty one, or with a token and no user: no `identity_token`.
//   - identify with a token: `pushToken`, the nested user and `identity_token`.
//   - identify without a token: no `identity_token`.
//   - a token given in the user traits reaches identify too.
//   - the token is kept with the user (Keychain and a relaunch); register with a user keeps it.
//   - a logout forgets the user and the token and keeps the device id and the push token.
//   - forgetDevice with a token: DELETE /v1/devices with push_token, device_id, identity_token.
//   - forgetDevice without a token sends the one kept with the user, or none.
//   - forgetDevice answered 404: no error and nothing is left on the device.
//   - forgetDevice answered 403 identity_verification_failed or 500: a typed error, nothing cleared.
//   - an erase leaves no identity, token, event or file on the device, in memory or on disk.
//   - enableSDK() turns the SDK back on; error messages name only methods that exist.
//   - the first load of the store deletes the key an earlier SDK version kept its proof under.
//   - register with a user: 401 identity_token_expired is renewed once and the repeat carries the new token.
//   - identify: the same, and the renewed token is the one kept with the user (memory and Keychain).
//   - identify with no provider: the 401 reaches the app and the user is not remembered.
//   - forgetDevice: renewed once, the repeat carries the new token, the phone is cleared.
//   - forgetDevice(externalId:) renews for that user when the SDK has no identified user (restart).
//   - a logout clears every token whatever the server answers.
//   - no log line holds an identity token.
//   - getPreferences and setPreferences carry the token and renew once; the provider comes from the configuration.
//   - a 401 with another code reaches the app without asking the provider.
//
// The register body is read against the generated fixture register_request.json; identify
// and the erasure have no fixture, so their expected bodies are built from the fixture's own token,
// device id and user.

// feature: privacy.erase (the erase call, forgetDevice; 404 wipes, 403 and 500 keep)

import XCTest
@testable import EspressoNotify

final class IdentityProofTests: XCTestCase {

    private let jwt = "eyJhbGciOiJFUzI1NiIsImtpZCI6ImswMSJ9.eyJzdWIiOiJ1c2VyLTEwMDEifQ.c2lnbmF0dXJl"

    private var fixture: [String: Any] = [:]
    private var token: String { fixture["pushToken"] as! String }
    private var deviceId: String { fixture["device_id"] as! String }
    private var fixtureUser: [String: Any] { fixture["user"] as! [String: Any] }
    private var externalId: String { fixtureUser["external_id"] as! String }
    private var userName: String { fixtureUser["name"] as! String }

    override func setUpWithError() throws {
        try super.setUpWithError()
        fixture = try ContractFixtures.object("register_request.json")
    }

    private func container() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_identity_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private var info: DeviceInfo {
        DeviceInfo(deviceId: deviceId, appVersion: fixture["app_version"] as? String,
                   osVersion: fixture["os_version"] as! String, timezone: fixture["timezone"] as! String,
                   locale: fixture["language"] as! String)
    }

    private struct Rig {
        let transport: DecodingTransport
        let store: EspressoStore
        let keychain: KeychainStore
        let backend: InMemoryKeychainBackend
        let devices: EspressoNotifyDevices
        let dir: URL
    }

    private func makeRig(registered: Bool = false) async throws -> Rig {
        let transport = DecodingTransport()
        let backend = InMemoryKeychainBackend()
        let kc = KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: backend)
        let dir = try container()
        let store = EspressoStore(transport: transport, container: dir, deviceId: deviceId, keychainStore: kc)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, keychainStore: kc)
        let rig = Rig(transport: transport, store: store, keychain: kc, backend: backend, devices: devices, dir: dir)
        if registered {
            try await devices.register(token: token)
            kc.set(deviceId, forKey: KeychainStore.Keys.deviceId)
        }
        return rig
    }

    private func body(_ call: DecodingTransport.Recorded) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(call.request.body)) as? [String: Any])
    }

    private func lastBody(_ rig: Rig, path: String) throws -> [String: Any] {
        try body(try XCTUnwrap(rig.transport.calls.last { $0.request.path == path }, "no call to \(path)"))
    }

    // MARK: - register

    func testIP1_registerWithAUserAndAProofSendsTheFixtureFieldsPlusIdentityHash() async throws {
        let rig = try await makeRig()
        try await rig.devices.register(
            token: token, user: EspressoNotifyUserTraits(externalId: externalId, name: userName, identityToken: jwt))

        let sent = try lastBody(rig, path: "/v1/devices/register")
        XCTAssertEqual(sent["identity_token"] as? String, jwt)
        for key in ["pushToken", "device_id", "app_version", "os_version", "timezone"] {
            XCTAssertEqual(sent[key] as? String, fixture[key] as? String, key)
        }
        // The language of the device is metadata.locale; the top-level language is the explicit choice of the app.
        XCTAssertNil(sent["language"])
        XCTAssertEqual((sent["metadata"] as? [String: Any])?["locale"] as? String, fixture["language"] as? String)
        let user = try XCTUnwrap(sent["user"] as? [String: Any])
        XCTAssertEqual(user["external_id"] as? String, externalId)
        XCTAssertEqual(user["name"] as? String, userName)
        // The wire shape is the generated contract plus the token (the fixture does not carry it).
        let accepted = Set(fixture.keys).union(["identity_token"])
        XCTAssertTrue(Set(sent.keys).isSubset(of: accepted), "unknown keys: \(Set(sent.keys).subtracting(accepted))")
    }

    func testIP2_registerWithoutAUsableProofSendsNoIdentityHash() async throws {
        let rig = try await makeRig()
        try await rig.devices.register(token: token, user: EspressoNotifyUserTraits(externalId: externalId, name: userName))
        XCTAssertNil(try lastBody(rig, path: "/v1/devices/register")["identity_token"], "no token given")

        try await rig.devices.register(
            token: token, user: EspressoNotifyUserTraits(externalId: externalId, identityToken: ""))
        XCTAssertNil(try lastBody(rig, path: "/v1/devices/register")["identity_token"], "an empty token is no token")

        try await rig.devices.register(token: token, user: EspressoNotifyUserTraits(identityToken: jwt))
        XCTAssertNil(try lastBody(rig, path: "/v1/devices/register")["identity_token"], "a token with no user proves nothing")
    }

    // MARK: - identify

    func testIP3_identifyWithAProofSendsIt() async throws {
        let rig = try await makeRig(registered: true)
        try await rig.devices.identify(externalId: externalId, user: EspressoNotifyUserTraits(name: userName),
                                       identityToken: jwt)

        let sent = try lastBody(rig, path: "/v1/devices/identify")
        XCTAssertEqual(sent["pushToken"] as? String, token)
        XCTAssertEqual(sent["identity_token"] as? String, jwt)
        let user = try XCTUnwrap(sent["user"] as? [String: Any])
        XCTAssertEqual(user["external_id"] as? String, externalId)
        XCTAssertEqual(user["name"] as? String, userName)
        XCTAssertEqual(Set(sent.keys), ["pushToken", "user", "identity_token"])
    }

    func testIP4_identifyWithoutAProofSendsNone() async throws {
        let rig = try await makeRig(registered: true)
        try await rig.devices.identify(externalId: externalId)
        let sent = try lastBody(rig, path: "/v1/devices/identify")
        XCTAssertNil(sent["identity_token"])
        XCTAssertEqual(Set(sent.keys), ["pushToken", "user"])
    }

    func testIP5_aProofInTheTraitsReachesIdentifyToo() async throws {
        let rig = try await makeRig(registered: true)
        try await rig.devices.identify(externalId: externalId,
                                       user: EspressoNotifyUserTraits(name: userName, identityToken: jwt))
        XCTAssertEqual(try lastBody(rig, path: "/v1/devices/identify")["identity_token"] as? String, jwt)
    }

    // MARK: - kept with the user

    func testIP6_theProofIsKeptWithTheUserAndComesBackAfterARelaunch() async throws {
        let rig = try await makeRig(registered: true)
        try await rig.devices.identify(externalId: externalId, identityToken: jwt)

        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.identityToken), jwt)
        let kept = await rig.store.identityToken
        XCTAssertEqual(kept, jwt)

        let relaunched = EspressoStore(transport: StubTransport(), container: try container(), keychainStore: rig.keychain)
        let restoredProof = await relaunched.identityToken
        let restoredUser = await relaunched.externalId
        XCTAssertEqual(restoredProof, jwt)
        XCTAssertEqual(restoredUser, externalId)

        // Identified again without a token: the old token does not stay behind for the new user.
        try await rig.devices.identify(externalId: "user-2002")
        let afterSecond = await rig.store.identityToken
        XCTAssertNil(afterSecond)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identityToken))
    }

    func testIP6b_registerWithAUserKeepsTheUserAndTheProof() async throws {
        let rig = try await makeRig()
        try await rig.devices.register(
            token: token, user: EspressoNotifyUserTraits(externalId: externalId, name: userName, identityToken: jwt))
        let user = await rig.store.externalId
        let kept = await rig.store.identityToken
        XCTAssertEqual(user, externalId)
        XCTAssertEqual(kept, jwt)
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.identity), externalId)
    }

    // MARK: - logout

    func testIP7_aLogoutForgetsTheUserAndTheProofAndKeepsTheDevice() async throws {
        let rig = try await makeRig(registered: true)
        try await rig.devices.identify(externalId: externalId, identityToken: jwt)
        let deviceBefore = await rig.store.deviceId
        let keychainDevice = rig.keychain.string(forKey: KeychainStore.Keys.deviceId)

        try await rig.devices.unregister(token: token)

        let user = await rig.store.externalId
        let kept = await rig.store.identityToken
        let deviceAfter = await rig.store.deviceId
        let storedToken = await rig.store.lastToken
        XCTAssertNil(user)
        XCTAssertNil(kept)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identity))
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identityToken))
        XCTAssertEqual(deviceAfter, deviceBefore, "the device id stays")
        XCTAssertEqual(deviceAfter, deviceId)
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.deviceId), keychainDevice, "and so does its Keychain copy")
        XCTAssertEqual(storedToken, token, "the push token stays")
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.pushToken), token)

        // The next login identifies the same device.
        try await rig.devices.identify(externalId: "user-2002")
        let again = await rig.store.deviceId
        XCTAssertEqual(again, deviceId)
    }

    // MARK: - forget

    private func forget(_ rig: Rig, identityToken: String? = nil, transport: StubTransport) async throws {
        try await ForgetDeviceHelper.performForget(
            transport: transport, store: rig.store, keychainStore: rig.keychain, container: rig.dir,
            identityToken: identityToken)
    }

    private func erasureBody(_ transport: StubTransport) throws -> [String: Any] {
        let call = try XCTUnwrap(transport.calls.first { $0.request.path == "/v1/devices" })
        XCTAssertEqual(call.request.method, "DELETE")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(call.request.body)) as? [String: Any])
    }

    func testIP8_forgetWithAProofSendsItWithTheTokenAndTheDeviceId() async throws {
        let rig = try await makeRig(registered: true)
        let erasure = StubTransport(); erasure.setResponses([.success(204)])

        try await forget(rig, identityToken: jwt, transport: erasure)

        let sent = try erasureBody(erasure)
        XCTAssertEqual(sent["push_token"] as? String, token)
        XCTAssertEqual(sent["device_id"] as? String, deviceId)
        XCTAssertEqual(sent["identity_token"] as? String, jwt)
        XCTAssertEqual(Set(sent.keys), ["push_token", "device_id", "identity_token"])
    }

    func testIP9_forgetUsesTheProofKeptWithTheUserOrSendsNone() async throws {
        let plain = try await makeRig(registered: true)
        let none = StubTransport(); none.setResponses([.success(204)])
        try await forget(plain, transport: none)
        XCTAssertNil(try erasureBody(none)["identity_token"])

        let identified = try await makeRig(registered: true)
        try await identified.devices.identify(externalId: externalId, identityToken: jwt)
        let kept = StubTransport(); kept.setResponses([.success(204)])
        try await forget(identified, transport: kept)
        XCTAssertEqual(try erasureBody(kept)["identity_token"] as? String, jwt)
    }

    func testIP10_aForgetTheServerAnswers404StillClearsTheDevice() async throws {
        let answer = try ContractFixtures.errorAnswer("error_404_unknown_device.json")
        let rig = try await makeRig(registered: true)
        try await rig.devices.identify(externalId: externalId, identityToken: jwt)
        let erasure = StubTransport()
        erasure.setResponses([.failure(EspressoNotifyError.http(
            status: answer.status, code: answer.bodyObject["code"] as? String, retryAfter: nil, path: "/v1/devices"))])

        try await forget(rig, transport: erasure)   // does not throw

        XCTAssertEqual(rig.backend.count, 0, "nothing left in the Keychain")
        let storedToken = await rig.store.lastToken
        let user = await rig.store.externalId
        let kept = await rig.store.identityToken
        XCTAssertNil(storedToken)
        XCTAssertNil(user)
        XCTAssertNil(kept)
    }

    func testIP11_aForgetTheServerRefusesRaisesATypedErrorAndClearsNothing() async throws {
        let refusal = try ContractFixtures.errorAnswer("error_403_identity.json")
        for failure: Error in [
            EspressoNotifyError.http(status: refusal.status, code: refusal.bodyObject["code"] as? String,
                                     retryAfter: nil, path: "/v1/devices"),
            EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: "/v1/devices"),
        ] {
            let rig = try await makeRig(registered: true)
            try await rig.devices.identify(externalId: externalId, identityToken: jwt)
            let erasure = StubTransport(); erasure.setResponses([.failure(failure)])

            do {
                try await forget(rig, transport: erasure)
                XCTFail("must throw")
            } catch EspressoNotifyError.http(let status, let code, _, let path) {
                XCTAssertEqual(path, "/v1/devices")
                if status == 403 { XCTAssertEqual(code, "identity_verification_failed") } else { XCTAssertEqual(status, 500) }
            }

            XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.pushToken), token, "nothing cleared")
            XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.identity), externalId)
            let storedToken = await rig.store.lastToken
            XCTAssertEqual(storedToken, token)
        }
    }

    // MARK: - erase leaves nothing

    func testIP12_anEraseLeavesNoIdentityTokenEventOrFileOnTheDevice() async throws {
        let rig = try await makeRig(registered: true)
        try await rig.devices.identify(externalId: externalId, user: EspressoNotifyUserTraits(name: userName),
                                       identityToken: jwt)
        // A queued event and an event the extension could not send both carry the token.
        let event = try XCTUnwrap(NSEHelpers.buildReceivedPayload(notificationId: 8123, pushToken: token))
        let failing = StubTransport(); failing.setResponses([.failure(URLError(.notConnectedToInternet))])
        let queued = EspressoStore(transport: failing, container: rig.dir, deviceId: deviceId, keychainStore: rig.keychain)
        await queued.enqueue(endpoint: "/v1/notifications/track", body: event, triggerFlush: false)
        NSEQueue.append(NSEQueue.Entry(endpoint: "/v1/notifications/track", body: event),
                        to: rig.dir.appendingPathComponent(NSEQueue.fileName))
        let erasure = StubTransport(); erasure.setResponses([.success(204)])

        try await ForgetDeviceHelper.performForget(
            transport: erasure, store: queued, keychainStore: rig.keychain, container: rig.dir)

        XCTAssertEqual(rig.backend.count, 0, "Keychain is empty")
        let files = try FileManager.default.contentsOfDirectory(atPath: rig.dir.path)
        XCTAssertEqual(files, [], "no queue file, no extension queue file")
        // Memory: a later write must not bring anything back.
        let memory = await (queued.lastToken, queued.externalId, queued.identityToken, queued.queueCount)
        XCTAssertNil(memory.0); XCTAssertNil(memory.1); XCTAssertNil(memory.2); XCTAssertEqual(memory.3, 0)
        await queued.enqueue(endpoint: "/v1/notifications/track", body: Data("later".utf8), triggerFlush: false)
        let secret = Data(token.utf8)
        for name in try FileManager.default.contentsOfDirectory(atPath: rig.dir.path) {
            let data = try Data(contentsOf: rig.dir.appendingPathComponent(name))
            XCTAssertNil(data.range(of: secret), "\(name) must not hold the token")
        }
    }

    func testIP12b_wipeLocalDataClearsWhatTheRunningSdkHolds() async throws {
        EspressoNotify.runtime = nil
        WireStub.reset()
        defer { EspressoNotify.runtime = nil; WireStub.reset() }
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend(),
                                      sessionConfiguration: WireStub.sessionConfiguration)
        let r = try XCTUnwrap(EspressoNotify.runtime)
        let store = r.store
        await store.setLastToken(token)
        await store.setExternalId(externalId)
        await store.setIdentityToken(jwt, keychainStore: nil)

        EspressoNotify.wipeLocalData()
        await r.devices.eraseGate.settled()          // the server confirmed (204): the device is gone too

        let storedToken = await store.lastToken
        let user = await store.externalId
        let kept = await store.identityToken
        XCTAssertNil(storedToken)
        XCTAssertNil(user)
        XCTAssertNil(kept)
    }

    /// An erase the server did not confirm keeps the push token the SDK holds (with the id and the key);
    /// the user and the identity token still go.
    func testIP12c_aWipeTheServerDidNotConfirmKeepsThePushTokenAndClearsTheUser() async throws {
        EspressoNotify.runtime = nil
        WireStub.reset()
        defer { EspressoNotify.runtime = nil; WireStub.reset() }
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend(),
                                      sessionConfiguration: WireStub.sessionConfiguration)
        let r = try XCTUnwrap(EspressoNotify.runtime)
        let store = r.store
        await store.setLastToken(token)
        await store.setExternalId(externalId)
        await store.setIdentityToken(jwt, keychainStore: nil)
        WireStub.script("/v1/devices", [.status(500)])

        EspressoNotify.wipeLocalData()
        await r.devices.eraseGate.settled()

        let storedToken = await store.lastToken
        let user = await store.externalId
        let kept = await store.identityToken
        XCTAssertEqual(storedToken, token)
        XCTAssertNil(user)
        XCTAssertNil(kept)
        XCTAssertEqual(WireStub.hits(to: "/v1/devices").count, 1)
    }

    // MARK: - enableSDK and honest messages

    func testIP13_enableSDKTurnsTheSdkBackOn() async throws {
        await EspressoNotify.enableSDK()           // before initialize: no crash
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil }
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend())
        let store = try XCTUnwrap(EspressoNotify.runtime?.store)

        await EspressoNotify.disableSDK()
        let disabled = await store.sdkDisabled
        XCTAssertTrue(disabled)

        await EspressoNotify.enableSDK()
        let enabled = await store.sdkDisabled
        XCTAssertFalse(enabled)
        await EspressoNotify.enableSDK()           // when it is not disabled: still fine
        let still = await store.sdkDisabled
        XCTAssertFalse(still)
    }

    func testIP13b_aMessageNamesOnlyMethodsThatExist() throws {
        // The public methods of EspressoNotify are the ones in the locked API dump.
        let baseline = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("api/EspressoNotify.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: baseline)) as? [String: Any])
        let nodes = try XCTUnwrap((root["ABIRoot"] as? [String: Any])?["children"] as? [[String: Any]])
        let entry = try XCTUnwrap(nodes.first { $0["kind"] as? String == "TypeDecl" && $0["name"] as? String == "EspressoNotify" })
        let methods = Set((entry["children"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        XCTAssertTrue(methods.contains("enableSDK"))

        let messages = [
            EspressoNotifyError.notInitialized.errorDescription,
            EspressoNotifyError.consentRequired.errorDescription,
            EspressoNotifyError.invalidProjectId("x").errorDescription,
            EspressoNotifyError.sdkDisabled.errorDescription,
            EspressoNotifyError.invalidArgument("x").errorDescription,
        ].compactMap { $0 }
        let named = try messages.flatMap { message -> [String] in
            let pattern = try NSRegularExpression(pattern: #"EspressoNotify\.([A-Za-z]+)"#)
            return pattern.matches(in: message, range: NSRange(message.startIndex..., in: message)).compactMap {
                Range($0.range(at: 1), in: message).map { String(message[$0]) }
            }
        }
        XCTAssertFalse(named.isEmpty)
        for name in named { XCTAssertTrue(methods.contains(name), "a message names EspressoNotify.\(name), which does not exist") }
        XCTAssertFalse(messages.contains { $0.contains("IOS-") }, "no internal ticket number in a message")
    }

    // MARK: - upgrade from an earlier version

    func testIP14_theFirstLoadOfTheStoreDeletesTheKeyAnEarlierVersionUsed() async throws {
        let backend = InMemoryKeychainBackend()
        let kc = KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: backend)
        kc.set(externalId, forKey: KeychainStore.Keys.identity)
        kc.set("a-value-an-earlier-version-kept", forKey: KeychainStore.Keys.legacyIdentityProof)

        let store = EspressoStore(transport: StubTransport(), container: try container(), keychainStore: kc)

        XCTAssertNil(kc.string(forKey: KeychainStore.Keys.legacyIdentityProof), "the old key is gone")
        let user = await store.externalId
        let kept = await store.identityToken
        XCTAssertEqual(user, externalId, "the user stays")
        XCTAssertNil(kept, "and the old value is not taken for a token")
    }

    // MARK: - renewal through the call sites

    private final class AskedFor: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String] = []
        func add(_ id: String) { lock.withLock { ids.append(id) } }
        var all: [String] { lock.withLock { ids } }
    }

    private let renewedJWT = "eyJhbGciOiJFUzI1NiIsImtpZCI6ImswMSJ9.eyJzdWIiOiJ1c2VyLTEwMDEiLCJleHAiOjk5OTk5OTk5OTl9.cmVuZXdlZA"

    private static func expired(_ path: String) -> Result<Int, Error> {
        httpFailure(401, code: "identity_token_expired", path: path)
    }

    private struct ScriptedRig {
        let transport: ScriptedTransport
        let store: EspressoStore
        let keychain: KeychainStore
        let devices: EspressoNotifyDevices
        let renewal: IdentityTokenRenewal
        let asked: AskedFor
        let dir: URL
    }

    private func scriptedRig(provider: Bool = true, throwing: Bool = false) throws -> ScriptedRig {
        let transport = ScriptedTransport()
        let kc = KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: InMemoryKeychainBackend())
        let dir = try container()
        let store = EspressoStore(transport: transport, container: dir, deviceId: deviceId, keychainStore: kc)
        let asked = AskedFor()
        let renewed = renewedJWT
        struct AppFailure: Error {}
        let renewal = IdentityTokenRenewal.make(
            provider: provider ? { @Sendable id in
                asked.add(id)
                if throwing { throw AppFailure() }
                return renewed
            } : nil,
            store: store, keychainStore: kc)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info,
                                            keychainStore: kc, identityTokens: renewal)
        return ScriptedRig(transport: transport, store: store, keychain: kc, devices: devices, renewal: renewal,
                           asked: asked, dir: dir)
    }

    private func sentTokens(_ rig: ScriptedRig, _ path: String) throws -> [String?] {
        try rig.transport.calls(to: path).map { try rig.transport.body(of: $0)["identity_token"] as? String }
    }

    func testIP15_aRegisterWithAUserRenewsAnExpiredTokenOnce() async throws {
        let rig = try scriptedRig()
        rig.transport.script("/v1/devices/register", [Self.expired("/v1/devices/register")])

        try await rig.devices.register(
            token: token, user: EspressoNotifyUserTraits(externalId: externalId, name: userName, identityToken: jwt))

        XCTAssertEqual(rig.asked.all, [externalId])
        XCTAssertEqual(try sentTokens(rig, "/v1/devices/register"), [jwt, renewedJWT])
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.identityToken), renewedJWT)
    }

    func testIP16_anIdentifyRenewsAnExpiredTokenOnceAndKeepsTheRenewedOne() async throws {
        let rig = try scriptedRig()
        try await rig.devices.register(token: token)
        rig.transport.script("/v1/devices/identify", [Self.expired("/v1/devices/identify")])

        try await rig.devices.identify(externalId: externalId, identityToken: jwt)

        XCTAssertEqual(rig.asked.all, [externalId], "one provider call")
        XCTAssertEqual(try sentTokens(rig, "/v1/devices/identify"), [jwt, renewedJWT], "one call and one repeat")
        let kept = await rig.store.identityToken
        XCTAssertEqual(kept, renewedJWT)
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.identityToken), renewedJWT)
        let user = await rig.store.externalId
        XCTAssertEqual(user, externalId)
    }

    func testIP17_anIdentifyWithNoProviderLeavesTheServerAnswerAndRemembersNoUser() async throws {
        let rig = try scriptedRig(provider: false)
        try await rig.devices.register(token: token)
        rig.transport.script("/v1/devices/identify", [Self.expired("/v1/devices/identify")])

        do {
            try await rig.devices.identify(externalId: externalId, identityToken: jwt)
            XCTFail("must throw")
        } catch EspressoNotifyError.http(let status, let code, _, _) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(code, "identity_token_expired")
        }

        XCTAssertEqual(rig.transport.calls(to: "/v1/devices/identify").count, 1, "no repeat")
        let user = await rig.store.externalId
        XCTAssertNil(user)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identityToken))
    }

    func testIP17b_aProviderThatThrowsLeavesTheServerAnswer() async throws {
        let rig = try scriptedRig(throwing: true)
        try await rig.devices.register(token: token)
        rig.transport.script("/v1/devices/identify", [Self.expired("/v1/devices/identify")])
        do {
            try await rig.devices.identify(externalId: externalId, identityToken: jwt)
            XCTFail("must throw")
        } catch EspressoNotifyError.http(let status, let code, _, _) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(code, "identity_token_expired", "the answer of the server, not the error of the provider")
        }
        XCTAssertEqual(rig.transport.calls(to: "/v1/devices/identify").count, 1)
    }

    func testIP18_aForgetRenewsAnExpiredTokenOnceThenClearsThePhone() async throws {
        let rig = try scriptedRig()
        try await rig.devices.register(token: token)
        try await rig.devices.identify(externalId: externalId, identityToken: jwt)
        let erasure = ScriptedTransport()
        erasure.script("/v1/devices", [Self.expired("/v1/devices")])

        try await ForgetDeviceHelper.performForget(
            transport: erasure, store: rig.store, keychainStore: rig.keychain, container: rig.dir, renewal: rig.renewal)

        XCTAssertEqual(rig.asked.all, [externalId])
        let tokens = try erasure.calls(to: "/v1/devices").map { try erasure.body(of: $0)["identity_token"] as? String }
        XCTAssertEqual(tokens, [jwt, renewedJWT], "the kept token, then the renewed one")
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.identityToken), nil)
        let kept = await rig.store.identityToken
        XCTAssertNil(kept)
        let seen = AskedFor()
        _ = try await rig.renewal.run(externalId: externalId, token: nil) { token -> Int in
            seen.add(token ?? "none")
            return 0
        }
        XCTAssertEqual(seen.all, ["none"], "the renewal holds no token after the erase")
    }

    func testIP19_aForgetRenewsForTheUserTheAppNamesWhenTheSdkHasNoIdentifiedUser() async throws {
        let rig = try scriptedRig()
        try await rig.devices.register(token: token)        // registered, but no user identified (an app restart)
        let erasure = ScriptedTransport()
        erasure.script("/v1/devices", [Self.expired("/v1/devices")])

        try await ForgetDeviceHelper.performForget(
            transport: erasure, store: rig.store, keychainStore: rig.keychain, container: rig.dir,
            identityToken: jwt, externalId: externalId, renewal: rig.renewal)

        XCTAssertEqual(rig.asked.all, [externalId])
        let tokens = try erasure.calls(to: "/v1/devices").map { try erasure.body(of: $0)["identity_token"] as? String }
        XCTAssertEqual(tokens, [jwt, renewedJWT])
    }

    func testIP19b_aForgetWithNoUserAndNoExternalIdIsNeverRenewed() async throws {
        let rig = try scriptedRig()
        try await rig.devices.register(token: token)
        let erasure = ScriptedTransport()
        erasure.script("/v1/devices", [Self.expired("/v1/devices")])
        do {
            try await ForgetDeviceHelper.performForget(
                transport: erasure, store: rig.store, keychainStore: rig.keychain, container: rig.dir,
                identityToken: jwt, renewal: rig.renewal)
            XCTFail("must throw")
        } catch EspressoNotifyError.http(let status, let code, _, _) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(code, "identity_token_expired")
        }
        XCTAssertEqual(rig.asked.all, [], "the provider needs a user to ask for")
        XCTAssertEqual(erasure.calls(to: "/v1/devices").count, 1)
    }

    func testIP20a_aLogoutClearsEveryTokenWhateverTheServerAnswers() async throws {
        for answer in [Result<Int, Error>.success(200), httpFailure(500, path: "/v1/devices/unregister")] {
            let rig = try scriptedRig()
            try await rig.devices.register(token: token)
            try await rig.devices.identify(externalId: externalId, identityToken: jwt)
            rig.transport.script("/v1/devices/unregister", [answer])

            _ = try? await rig.devices.unregister(token: token)

            let kept = await rig.store.identityToken
            XCTAssertNil(kept, "memory")
            XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identityToken), "Keychain")
            // And the helper holds none: the next identify of the same user sends no token.
            try await rig.devices.identify(externalId: externalId)
            let sent = try sentTokens(rig, "/v1/devices/identify")
            XCTAssertEqual(sent.last ?? "missing", nil, "no token survives the logout")
        }
    }

    func testIP21_noLogLineHoldsAnIdentityToken() async throws {
        final class Lines: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func add(_ line: String) { lock.withLock { items.append(line) } }
            var all: [String] { lock.withLock { items } }
        }
        let lines = Lines()
        EspressoLog.level = .verbose
        EspressoLog.sink = { _, text in lines.add(text) }
        defer { EspressoLog.sink = nil; EspressoLog.level = .error }

        let rig = try scriptedRig()
        try await rig.devices.register(token: token)
        rig.transport.script("/v1/devices/identify", [Self.expired("/v1/devices/identify")])
        try await rig.devices.identify(externalId: externalId, identityToken: jwt)
        let failing = scriptedFailure()
        _ = try? await failing.devices.identify(externalId: externalId, identityToken: jwt)

        XCTAssertFalse(lines.all.isEmpty, "the flows do log")
        XCTAssertFalse(lines.all.contains { $0.contains(jwt) || $0.contains(renewedJWT) },
                       "a log line holds a token: \(lines.all)")
    }

    private func scriptedFailure() -> ScriptedRig {
        // a rig whose identify keeps failing with the expired answer and no provider
        let rig = try! scriptedRig(provider: false)
        rig.transport.script("/v1/devices/identify", [Self.expired("/v1/devices/identify")])
        return rig
    }

    // MARK: - preferences, with the provider set on the configuration

    private static let expiredBody = Data(#"{"error":"identity_token_expired","code":"identity_token_expired"}"#.utf8)

    private func startRuntime(asked: AskedFor, answer: String? = nil) async throws -> EspressoStore {
        WireStub.reset()
        EspressoNotify.runtime = nil
        addTeardownBlock { EspressoNotify.runtime = nil; WireStub.reset() }
        let renewed = answer ?? renewedJWT
        try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_abc123", identityTokenProvider: { id in
                asked.add(id)
                return renewed
            }),
            keychainBackend: InMemoryKeychainBackend(), sessionConfiguration: WireStub.sessionConfiguration)
        let store = try XCTUnwrap(EspressoNotify.runtime?.store)
        await store.setLastToken(token)
        await store.setExternalId(externalId)
        await store.setIdentityToken(jwt, keychainStore: nil)
        return store
    }

    private func wireTokens(_ path: String) -> [String?] {
        WireStub.hits(to: path).map { $0.json?["identity_token"] as? String }
    }

    func testIP22a_getPreferencesCarriesTheTokenAndRenewsOnce() async throws {
        let asked = AskedFor()
        _ = try await startRuntime(asked: asked)
        WireStub.script("/v1/preferences/query", [.status(401, body: Self.expiredBody), .status(200, body: Data("[]".utf8))])

        let preferences = try await EspressoNotify.getPreferences()

        XCTAssertEqual(preferences, [])
        XCTAssertEqual(asked.all, [externalId], "one provider call, for the user")
        XCTAssertEqual(wireTokens("/v1/preferences/query"), [jwt, renewedJWT], "the kept token, then one repeat with the new one")
    }

    func testIP22b_setPreferencesCarriesTheTokenAndRenewsOnce() async throws {
        let asked = AskedFor()
        _ = try await startRuntime(asked: asked)
        WireStub.script("/v1/preferences", [.status(401, body: Self.expiredBody), .status(200, body: Data(#"{"updated":1}"#.utf8))])

        let updated = try await EspressoNotify.setPreferences([EspressoNotify.Preference(categoryIdentifier: "offers", optedOut: true)])

        XCTAssertEqual(updated, 1)
        XCTAssertEqual(asked.all, [externalId])
        XCTAssertEqual(wireTokens("/v1/preferences"), [jwt, renewedJWT])
    }

    func testIP22c_aTokenTheAppPassesWinsOverTheKeptOne() async throws {
        let asked = AskedFor()
        _ = try await startRuntime(asked: asked)
        WireStub.script("/v1/preferences/query", [.status(200, body: Data("[]".utf8))])
        _ = try await EspressoNotify.getPreferences(identityToken: "from-the-app")
        XCTAssertEqual(wireTokens("/v1/preferences/query"), ["from-the-app"])
        XCTAssertEqual(asked.all, [])
    }

    func testIP22d_aRenewedTokenForAnExplicitUserAfterARestart() async throws {
        let asked = AskedFor()
        let store = try await startRuntime(asked: asked)
        await store.setExternalId(nil)                       // the app restarted: no identified user
        WireStub.script("/v1/preferences/query", [.status(401, body: Self.expiredBody), .status(200, body: Data("[]".utf8))])

        _ = try await EspressoNotify.getPreferences(externalId: externalId, identityToken: jwt)

        XCTAssertEqual(asked.all, [externalId])
        XCTAssertEqual(wireTokens("/v1/preferences/query"), [jwt, renewedJWT])
    }

    func testIP23_a401WithAnotherCodeReachesTheAppWithoutAskingTheProvider() async throws {
        let asked = AskedFor()
        _ = try await startRuntime(asked: asked)
        WireStub.script("/v1/preferences/query", [.status(401, body: Data(#"{"error":"invalid_project_key","code":"invalid_project_key"}"#.utf8))])
        do {
            _ = try await EspressoNotify.getPreferences()
            XCTFail("must throw")
        } catch EspressoNotifyError.http(let status, let code, _, _) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(code, "invalid_project_key")
        }
        XCTAssertEqual(asked.all, [])
        XCTAssertEqual(WireStub.hits(to: "/v1/preferences/query").count, 1)
    }
}

// feature: identity.identify
// feature: identity.token
// feature: identity.optional-name
