// `wipeLocalData` makes one attempt to erase the device on the server.
//
// The real transport, signer and store run behind a recording URL stub, over a signing key that lives in
// memory (never the login keychain). The facade tests start the running SDK the same way, with signing off.
//
//   - the identity token held before the wipe is read first and the erase carries it, with the X-KM-*
//     headers of the current key and X-KM-Device-Id the old id; the body names the device id only
//   - nothing about the attempt or the identity token is written to the Keychain
//   - 204 confirms: key, id and push token go, the FCM bridge is told once, the next register is a new device
//   - 404 `not_found` confirms the same way
//   - every other answer, and no network: the user data goes, id, key and push token stay, one warning,
//     no second erase (not at the next initialize, not before the next register)
//   - a register called right after the wipe goes out after the answer
//   - forgetDevice keeps its single erase; after 204 (and 404) key, id and push token go
//   - the outcome rule: 204 and 404 `not_found` only
//
// feature: privacy.wipe-local-data

import CryptoKit
import Security
import XCTest
@testable import EspressoNotify

/// A software P-256 key kept in memory: never the Keychain.
private final class MemoryKeys: @unchecked Sendable {
    private let lock = NSLock()
    private var key: SecKey?
    private var made = 0

    var createdCount: Int { lock.withLock { made } }
    var hasKey: Bool { lock.withLock { key != nil } }

    var store: SigningKeyStore {
        SigningKeyStore(
            find: { self.lock.withLock { self.key } },
            create: { try self.make() },
            remove: { self.lock.withLock { self.key = nil } })
    }

    private func make() throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false],
        ]
        var error: Unmanaged<CFError>?
        guard let made = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw SigningError.keyGenerationFailed("test key")
        }
        lock.withLock { key = made; self.made += 1 }
        return made
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    private var observer: NSObjectProtocol?
    var value: Int { lock.withLock { n } }
    func observe(_ name: Notification.Name) {
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [self] _ in
            lock.withLock { n += 1 }
        }
        lock.withLock { observer = token }
    }
    func stopObserving() {
        if let token = lock.withLock({ observer }) { NotificationCenter.default.removeObserver(token) }
    }
}

final class WipeEraseTests: XCTestCase {

    private static let fiveHeaders = ["X-KM-Device-Id", "X-KM-Timestamp", "X-KM-Nonce", "X-KM-Signature", "X-KM-Sig-Alg"]
    private let oldId = "device-old-1"
    private let pushToken = "apns-token-1"
    private let user = "user-1001"
    private let identityJWT = "jwt.identity.old"

    override func setUp() {
        super.setUp()
        WireStub.reset()
        EspressoNotify.runtime = nil
    }

    override func tearDown() {
        WireStub.reset()
        EspressoNotify.runtime = nil
        EspressoLog.sink = nil
        EspressoLog.level = .error
        super.tearDown()
    }

    // MARK: - Rig

    private struct Rig {
        let backend: InMemoryKeychainBackend
        let keychain: KeychainStore
        let keys: MemoryKeys
        let signer: SecureEnclaveRequestSigner
        let store: EspressoStore
        let devices: EspressoNotifyDevices
        let identityTokens: IdentityTokenRenewal
        let wipe: LocalWipe
        let container: URL
        let transport: EspressoTransport
    }

    private func makeRig(identityTokenInMemory: String? = nil) async throws -> Rig {
        let backend = InMemoryKeychainBackend()
        let keychain = KeychainStore(service: "com.espresso.wipe.test.\(UUID().uuidString)", accessGroup: nil, backend: backend)
        keychain.set(pushToken, forKey: KeychainStore.Keys.pushToken)
        keychain.set(oldId, forKey: KeychainStore.Keys.deviceId)
        keychain.set(user, forKey: KeychainStore.Keys.identity)
        keychain.set(identityJWT, forKey: KeychainStore.Keys.identityToken)
        keychain.set("deadbeef", forKey: KeychainStore.Keys.signingSecret)
        keychain.set("1", forKey: KeychainStore.Keys.consentGiven)

        let keys = MemoryKeys()
        let signer = SecureEnclaveRequestSigner(deviceId: oldId, keyStore: keys.store)
        _ = try signer.ensureKey()                       // the device has been signing for a while
        let transport = try EspressoTransport(config: EspressoConfig(projectId: "pk_test_wipe"),
                                              sessionConfiguration: WireStub.sessionConfiguration)
        _ = SigningTransportWrapper(base: transport, signer: signer)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_wipe_erase_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = EspressoStore(transport: transport, container: dir, deviceId: oldId, keychainStore: keychain)
        let identityTokens = IdentityTokenRenewal.make(provider: nil, store: store, keychainStore: keychain)
        if let identityTokenInMemory {
            _ = try await identityTokens.run(externalId: user, token: identityTokenInMemory) { _ in 0 }
        }
        let devices = EspressoNotifyDevices(
            transport: transport, store: store,
            deviceInfo: DeviceInfo(deviceId: oldId, appVersion: "1.0", osVersion: "17.0", timezone: "UTC", locale: "en-US"),
            keychainStore: keychain, signer: signer, identityTokens: identityTokens)
        let wipe = LocalWipe(transport: transport, store: store, keychainStore: keychain, container: dir,
                             appGroupId: nil, identityTokens: identityTokens, devices: devices, signer: signer)
        WireStub.script("/v1/devices/register", [.status(200, body: try ContractFixtures.body("register_response.json")),
                                                  .status(200, body: try ContractFixtures.body("register_response.json"))])
        return Rig(backend: backend, keychain: keychain, keys: keys, signer: signer, store: store, devices: devices,
                   identityTokens: identityTokens, wipe: wipe, container: dir, transport: transport)
    }

    private func scriptRegisters() throws {
        let ok = WireStub.Reply.status(200, body: try ContractFixtures.body("register_response.json"))
        WireStub.script("/v1/devices/register", [ok, ok, ok])
    }

    private func erases() -> [WireStub.Hit] { WireStub.hits(to: "/v1/devices").filter { $0.method == "DELETE" } }

    private func warnings(_ run: () async throws -> Void) async rethrows -> [String] {
        let lines = LockedValue<[String]>([])
        EspressoLog.level = .warn
        EspressoLog.sink = { level, text in if level == .warn { lines.withLock { $0.append(text) } } }
        try await run()
        return lines.withLock { $0 }.filter { $0.contains("device_erase_not_confirmed") }
    }

    /// Count the posts of the notification the FCM bridge listens for.
    private func countConfirmations() -> Counter {
        let counter = Counter()
        counter.observe(DeviceErase.confirmedNotification)
        addTeardownBlock { counter.stopObserving() }
        return counter
    }


    func testWE1_theEraseCarriesTheHeldIdentityTokenTheCurrentKeyAndTheOldIdOnly() async throws {
        let rig = try await makeRig(identityTokenInMemory: "jwt.identity.memory")
        WireStub.script("/v1/devices", [.status(204)])

        rig.wipe.run()
        await rig.devices.eraseGate.settled()

        let hits = erases()
        XCTAssertEqual(hits.count, 1, "one erase attempt")
        let hit = try XCTUnwrap(hits.first)
        let body = try XCTUnwrap(hit.json)
        XCTAssertEqual(body["device_id"] as? String, oldId)
        XCTAssertNil(body["push_token"], "the device id alone reaches every row of the device")
        XCTAssertEqual(body["identity_token"] as? String, "jwt.identity.memory",
                       "the token the SDK held in memory, read before the wipe cleared it")
        for header in Self.fiveHeaders { XCTAssertNotNil(hit.headers[header], header) }
        XCTAssertEqual(hit.headers["X-KM-Device-Id"], oldId, "signed as the old device")
        XCTAssertEqual(rig.keys.createdCount, 1, "signed with the key the device already had")
    }

    func testWE1b_withoutAMemoryTokenTheTokenOfTheIdentifiedUserIsUsedAndAnAnonymousDeviceSendsNone() async throws {
        let rig = try await makeRig()
        WireStub.script("/v1/devices", [.status(204)])
        rig.wipe.run()
        await rig.devices.eraseGate.settled()
        XCTAssertEqual(erases().first?.json?["identity_token"] as? String, identityJWT, "the kept token of the identified user")

        WireStub.reset()
        let anonymous = try await makeRig()
        anonymous.keychain.delete(forKey: KeychainStore.Keys.identity)
        anonymous.keychain.delete(forKey: KeychainStore.Keys.identityToken)
        let store = EspressoStore(transport: anonymous.transport, container: anonymous.container, deviceId: oldId,
                                  keychainStore: anonymous.keychain)
        let devices = EspressoNotifyDevices(transport: anonymous.transport, store: store,
                                            deviceInfo: DeviceInfo(deviceId: oldId, appVersion: nil, osVersion: "17", timezone: "UTC", locale: "en"),
                                            keychainStore: anonymous.keychain, signer: anonymous.signer)
        let wipe = LocalWipe(transport: anonymous.transport, store: store, keychainStore: anonymous.keychain,
                             container: anonymous.container, appGroupId: nil, identityTokens: anonymous.identityTokens,
                             devices: devices, signer: anonymous.signer)
        wipe.run()
        await devices.eraseGate.settled()
        let hit = try XCTUnwrap(erases().first)
        XCTAssertNil(hit.json?["identity_token"])
        XCTAssertEqual(hit.json?["device_id"] as? String, oldId)
    }


    func testWE2_nothingAboutTheAttemptOrTheIdentityTokenIsWrittenToTheKeychain() async throws {
        let rig = try await makeRig(identityTokenInMemory: "jwt.identity.memory")
        WireStub.script("/v1/devices", [.status(500)])

        rig.wipe.run()
        await rig.devices.eraseGate.settled()

        XCTAssertEqual(rig.backend.count, 2, "only the device id and the push token are left")
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.deviceId), oldId)
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.pushToken), pushToken)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.container.appendingPathComponent("espresso_queue.json").path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: rig.container.path)
        XCTAssertEqual(leftovers, [], "no record of the attempt on disk")
    }


    func testWE3_204DropsTheKeyTheIdAndTheTokenAndTheNextRegisterIsANewDevice() async throws {
        try await assertConfirmed(by: .status(204))
    }

    func testWE4_404NotFoundConfirmsTheSameWay() async throws {
        try await assertConfirmed(by: .status(404, body: Data(#"{"error":"not found","code":"not_found"}"#.utf8)))
    }

    private func assertConfirmed(by reply: WireStub.Reply) async throws {
        let rig = try await makeRig()
        let confirmations = countConfirmations()
        WireStub.script("/v1/devices", [reply])

        let logged = await warnings {
            rig.wipe.run()
            await rig.devices.eraseGate.settled()
        }

        XCTAssertEqual(logged, [], "a confirmed erase warns about nothing")
        XCTAssertEqual(erases().count, 1)
        XCTAssertFalse(rig.keys.hasKey, "the signing key went")
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.pushToken), nil, "the stored push token went")
        XCTAssertEqual(confirmations.value, 1, "the FCM bridge is told once")
        let tokenInMemory = await rig.store.lastToken
        XCTAssertNil(tokenInMemory)
        let newId = try XCTUnwrap(rig.keychain.string(forKey: KeychainStore.Keys.deviceId))
        XCTAssertNotEqual(newId, oldId, "a new device id, never the old one back")
        let storeId = await rig.store.deviceId
        XCTAssertEqual(storeId, newId)

        try await rig.devices.register(token: "apns-token-2")
        let register = try XCTUnwrap(WireStub.hits(to: "/v1/devices/register").first)
        let body = try XCTUnwrap(register.json)
        XCTAssertEqual(body["device_id"] as? String, newId, "the next register carries the new device id")
        XCTAssertEqual(register.headers["X-KM-Device-Id"], newId)
        XCTAssertNotNil(body["signing_public_key"], "and a new key")
        XCTAssertEqual(rig.keys.createdCount, 2)
    }


    private func notConfirmedReplies() -> [(String, WireStub.Reply)] {
        func coded(_ status: Int, _ code: String) -> WireStub.Reply {
            .status(status, body: Data(#"{"code":"\#(code)"}"#.utf8))
        }
        return [
            ("403 identity_verification_failed", coded(403, "identity_verification_failed")),
            ("401 identity_token_expired", coded(401, "identity_token_expired")),
            ("401 attestation_required", coded(401, "attestation_required")),
            ("503 attestation_required", coded(503, "attestation_required")),
            ("401 unknown_signing_key", coded(401, "unknown_signing_key")),
            ("500", .status(500)),
            ("404 without the not_found code", .status(404)),
            ("no network", .offline),
        ]
    }

    func testWE5_everyOtherAnswerWipesTheUserDataAndKeepsTheIdTheKeyAndTheToken() async throws {
        for (name, reply) in notConfirmedReplies() {
            WireStub.reset()
            let rig = try await makeRig()
            let confirmations = countConfirmations()
            WireStub.script("/v1/devices", [reply])

            let logged = await warnings {
                rig.wipe.run()
                await rig.devices.eraseGate.settled()
            }

            XCTAssertEqual(logged.count, 1, "\(name): one warning")
            XCTAssertEqual(erases().count, 1, "\(name): one erase")
            XCTAssertEqual(confirmations.value, 0, "\(name): the FCM bridge is not told")
            XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identity), "\(name): user data wiped")
            XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identityToken), name)
            XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.signingSecret), name)
            XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.consentGiven), name)
            XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.deviceId), oldId, "\(name): id kept")
            XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.pushToken), pushToken, "\(name): token kept")
            let tokenInMemory = await rig.store.lastToken
            XCTAssertEqual(tokenInMemory, pushToken, "\(name): the token the SDK holds is kept")
            XCTAssertTrue(rig.keys.hasKey, "\(name): key kept")

            // The register after it goes out at once, under the old id and the kept key, with no erase before it.
            try await rig.devices.register(token: pushToken)
            XCTAssertEqual(erases().count, 1, "\(name): no second erase before the register")
            let register = try XCTUnwrap(WireStub.hits(to: "/v1/devices/register").first)
            XCTAssertEqual(register.json?["device_id"] as? String, oldId, name)
            XCTAssertEqual(register.headers["X-KM-Device-Id"], oldId, name)
            XCTAssertEqual(rig.keys.createdCount, 1, "\(name): no new key")
        }
    }

    func testWE5b_theNextInitializeSendsNoSecondErase() async throws {
        let backend = InMemoryKeychainBackend()
        let config = EspressoConfig(projectId: "pk_test_wipe", autoTrack: false)
        try EspressoNotify.initialize(config, keychainBackend: backend, sessionConfiguration: WireStub.sessionConfiguration)
        let first = try XCTUnwrap(EspressoNotify.runtime)
        try scriptRegisters()
        let id = await first.store.deviceId
        WireStub.script("/v1/devices", [.status(500)])

        EspressoNotify.wipeLocalData()
        await first.devices.eraseGate.settled()
        XCTAssertEqual(erases().count, 1)

        EspressoNotify.runtime = nil                    // the app is closed and opened again
        try EspressoNotify.initialize(config, keychainBackend: backend, sessionConfiguration: WireStub.sessionConfiguration)
        let second = try XCTUnwrap(EspressoNotify.runtime)
        await second.devices.eraseGate.settled()
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(erases().count, 1, "nothing was stored, so nothing is sent again")
        let kept = await second.store.deviceId
        XCTAssertEqual(kept, id, "the device id is the one it was")
    }


    func testWE6_aRegisterCalledRightAfterTheWipeGoesOutAfterTheAnswer() async throws {
        let rig = try await makeRig()
        WireStub.script("/v1/devices", [.status(204)])

        rig.wipe.run()
        try await rig.devices.register(token: "apns-token-2")

        let order = WireStub.allHits.map { "\($0.method) \($0.path)" }
        XCTAssertEqual(order, ["DELETE /v1/devices", "POST /v1/devices/register"])
        let newId = rig.keychain.string(forKey: KeychainStore.Keys.deviceId)
        XCTAssertNotEqual(newId, oldId)
        XCTAssertEqual(WireStub.hits(to: "/v1/devices/register").first?.json?["device_id"] as? String, newId,
                       "it went out as the new device the answer made")
    }

    // MARK: - Facade

    func testWE9_theFacadeWipesAtOnceAndTheConfirmedEraseStartsANewDevice() async throws {
        let backend = InMemoryKeychainBackend()
        let config = EspressoConfig(projectId: "pk_test_wipe", autoTrack: false)
        try EspressoNotify.initialize(config, keychainBackend: backend, sessionConfiguration: WireStub.sessionConfiguration)
        let r = try XCTUnwrap(EspressoNotify.runtime)
        try scriptRegisters()
        let id = await r.store.deviceId
        try await r.devices.register(token: "apns-token-1")
        await r.store.setExternalId(user)

        EspressoNotify.wipeLocalData()
        XCTAssertNil(r.keychainStore.string(forKey: KeychainStore.Keys.identity), "the user data went before the call returned")
        await r.devices.eraseGate.settled()

        let body = try XCTUnwrap(erases().first?.json)
        XCTAssertEqual(body["device_id"] as? String, id)
        XCTAssertNil(body["push_token"])
        let newId = r.devices.currentDeviceId
        XCTAssertNotEqual(newId, id)
        XCTAssertEqual(r.keychainStore.string(forKey: KeychainStore.Keys.deviceId), newId)
        XCTAssertNil(r.keychainStore.string(forKey: KeychainStore.Keys.pushToken))
        try await r.devices.register(token: "apns-token-2")
        XCTAssertEqual(WireStub.hits(to: "/v1/devices/register").last?.json?["device_id"] as? String, newId)
    }


    func testWE7_forgetDeviceSendsOneEraseAndAfterA204OrA404StartsANewDevice() async throws {
        for reply in [WireStub.Reply.status(204), .status(404, body: Data(#"{"code":"not_found"}"#.utf8))] {
            WireStub.reset()
            let rig = try await makeRig()
            WireStub.script("/v1/devices", [reply])

            try await ForgetDeviceHelper.performForget(
                transport: rig.transport, store: rig.store, keychainStore: rig.keychain, container: rig.container,
                renewal: rig.identityTokens, afterConfirmed: { await rig.wipe.dropDevice() })

            let hits = erases()
            XCTAssertEqual(hits.count, 1, "forgetDevice sends exactly one erase")
            let body = try XCTUnwrap(hits.first?.json)
            XCTAssertEqual(body["device_id"] as? String, oldId, "its body is unchanged: the id")
            XCTAssertEqual(body["push_token"] as? String, pushToken, "and the token")
            XCTAssertFalse(rig.keys.hasKey, "the key went")
            XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.pushToken))
            let newId = try XCTUnwrap(rig.keychain.string(forKey: KeychainStore.Keys.deviceId))
            XCTAssertNotEqual(newId, oldId)

            try await rig.devices.register(token: "apns-token-2")
            let register = try XCTUnwrap(WireStub.hits(to: "/v1/devices/register").first)
            XCTAssertEqual(register.json?["device_id"] as? String, newId, "the next register carries a new device id")
            XCTAssertEqual(register.headers["X-KM-Device-Id"], newId)
            XCTAssertEqual(rig.keys.createdCount, 2, "and a new key")
            XCTAssertEqual(erases().count, 1, "no second erase")
        }
    }

    func testWE7b_theFacadeForgetDeviceDropsTheDeviceAfterItsConfirmedErase() async throws {
        let backend = InMemoryKeychainBackend()
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_wipe", autoTrack: false),
                                      keychainBackend: backend, sessionConfiguration: WireStub.sessionConfiguration)
        let r = try XCTUnwrap(EspressoNotify.runtime)
        try scriptRegisters()
        let id = await r.store.deviceId
        try await r.devices.register(token: "apns-token-1")

        try await EspressoNotify.forgetDevice()

        XCTAssertEqual(erases().count, 1)
        XCTAssertNotEqual(r.devices.currentDeviceId, id)
        XCTAssertNil(r.keychainStore.string(forKey: KeychainStore.Keys.pushToken))
    }


    func testWE8_onlyA204AndA404NotFoundConfirm() {
        XCTAssertTrue(DeviceErase.isConfirmed(nil))
        XCTAssertTrue(DeviceErase.isConfirmed(EspressoNotifyError.http(status: 404, code: "not_found", retryAfter: nil, path: "/v1/devices")))
        XCTAssertFalse(DeviceErase.isConfirmed(EspressoNotifyError.http(status: 404, code: nil, retryAfter: nil, path: "/v1/devices")))
        for status in [400, 401, 403, 409, 429, 500, 503] {
            XCTAssertFalse(DeviceErase.isConfirmed(EspressoNotifyError.http(status: status, code: "not_found", retryAfter: nil, path: "/v1/devices")), "\(status)")
        }
        XCTAssertFalse(DeviceErase.isConfirmed(EspressoNotifyError.transport(URLError(.timedOut))))
        XCTAssertFalse(DeviceErase.isConfirmed(EspressoNotifyError.transport(URLError(.notConnectedToInternet))))
        XCTAssertFalse(DeviceErase.isConfirmed(EspressoNotifyError.signingUnavailable))
    }
}
