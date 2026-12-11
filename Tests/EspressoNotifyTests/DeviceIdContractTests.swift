// The device id on the wire, and the new id of a reinstall.
//
// The wire shapes are the generated contract fixtures register_request.json, register_request_signed.json and
// error_403_device_mismatch.json. The running SDK is started the way an app starts it (`initialize` with signing on)
// over an in-memory Keychain and a signing key that lives in memory, against a recording URL stub.
//
//   - the register body is read against register_request.json: every field is one of the fixture's and the device id is
//     a text of 1 to 128 characters, the same on every register of a launch
//   - the signed register is read against register_request_signed.json: the five X-KM-* headers of the fixture, the
//     header X-KM-Device-Id is the body's device_id, the canonical string of the SDK is the fixture's and its
//     signature verifies with the body's signing_public_key
//   - 403 `device_mismatch` (error_403_device_mismatch.json) is the generic HTTP error, not the typed signing case, and
//     the register is not retried
//   - reinstall: the Keychain keeps a device id and the signing key is gone -> a new device id, a new key, and the
//     register is signed with the new id; the next launch keeps that id
//   - the id and the key are both there -> the same id, no new key
//   - after a `wipeLocalData` whose erase was not confirmed (id and key kept) -> the same id, no new key, the register
//     is signed with the kept key
//   - after a `wipeLocalData` whose erase was confirmed (id and key dropped) -> a new id and a new key, and the id
//     stays the same from then on
//   - the rule on its own (`DeviceInfo.current`): no key -> new id (persisted, never the IDFV); a key, a key that cannot
//     be read, no signing, or a developer override -> the stored id; while consent is missing nothing is written
//
// feature: registration.device-id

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

final class DeviceIdContractTests: XCTestCase {

    private static let fiveHeaders = ["X-KM-Device-Id", "X-KM-Timestamp", "X-KM-Nonce", "X-KM-Signature", "X-KM-Sig-Alg"]
    private let storedId = "device-before-the-reinstall-1"
    private let service = "com.espressonotify.sdk"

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

    // MARK: - Helpers

    private func config() -> EspressoConfig {
        EspressoConfig(projectId: "pk_test_device_id", autoTrack: false, signingEnabled: true)
    }

    /// The app opens: a runtime over this Keychain and this key, with every register answered 200.
    private func launch(_ backend: InMemoryKeychainBackend, _ keys: MemoryKeys) throws -> EspressoRuntime {
        EspressoNotify.runtime = nil
        let ok = WireStub.Reply.status(200, body: try ContractFixtures.body("register_response.json"))
        WireStub.script("/v1/devices/register", [ok, ok, ok, ok])
        try EspressoNotify.initialize(config(), keychainBackend: backend,
                                      sessionConfiguration: WireStub.sessionConfiguration,
                                      signingKeyStore: keys.store)
        return try XCTUnwrap(EspressoNotify.runtime)
    }

    private func keychain(_ backend: InMemoryKeychainBackend) -> KeychainStore {
        KeychainStore(service: service, accessGroup: nil, backend: backend)
    }

    private func makeKey(_ keys: MemoryKeys) throws {
        _ = try SecureEnclaveRequestSigner(deviceId: storedId, keyStore: keys.store).ensureKey()
    }

    private func registers() -> [WireStub.Hit] { WireStub.hits(to: "/v1/devices/register") }

    private func erases() -> [WireStub.Hit] { WireStub.hits(to: "/v1/devices").filter { $0.method == "DELETE" } }

    private func body(_ hit: WireStub.Hit) throws -> [String: Any] { try XCTUnwrap(hit.json) }

    /// The signature of a signed register verifies with the public key its own body carries, over the canonical string
    /// of that request and the device id of its header.
    private func assertSigned(_ hit: WireStub.Hit, as id: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let json = try body(hit)
        XCTAssertEqual(json["device_id"] as? String, id, file: file, line: line)
        for header in Self.fiveHeaders { XCTAssertNotNil(hit.headers[header], header, file: file, line: line) }
        XCTAssertEqual(hit.headers["X-KM-Device-Id"], id, file: file, line: line)
        let spki = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(json["signing_public_key"] as? String)), file: file, line: line)
        let publicKey = try P256.Signing.PublicKey(derRepresentation: spki)
        let canonical = SecureEnclaveRequestSigner.buildCanonical(
            method: "POST", path: "/v1/devices/register", query: [:], body: try XCTUnwrap(hit.body),
            ts: try XCTUnwrap(Int64(try XCTUnwrap(hit.headers["X-KM-Timestamp"]))),
            nonce: try XCTUnwrap(hit.headers["X-KM-Nonce"]), deviceId: id)
        let raw = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(hit.headers["X-KM-Signature"])))
        XCTAssertTrue(publicKey.isValidSignature(
            try P256.Signing.ECDSASignature(rawRepresentation: raw), for: Data(canonical.utf8)),
                      "the signature verifies with the key of the body", file: file, line: line)
    }


    func testDI1_theRegisterBodyIsReadAgainstTheFixtureAndTheDeviceIdIsStable() async throws {
        let fixture = try ContractFixtures.object("register_request.json")
        XCTAssertTrue(fixture["device_id"] is String, "the fixture names device_id as a text")
        let backend = InMemoryKeychainBackend()
        let r = try launch(backend, MemoryKeys())

        try await r.devices.register(token: "apns-token-di1")
        try await r.devices.register(token: "apns-token-di1b")

        let hits = registers()
        XCTAssertEqual(hits.count, 2)
        let accepted = Set(fixture.keys)
        var ids: [String] = []
        for hit in hits {
            let json = try body(hit)
            XCTAssertTrue(Set(json.keys).isSubset(of: accepted), "fields outside the fixture: \(Set(json.keys).subtracting(accepted))")
            let id = try XCTUnwrap(json["device_id"] as? String)
            XCTAssertTrue((1...128).contains(id.count), "device_id is 1 to 128 characters")
            ids.append(id)
        }
        XCTAssertEqual(Set(ids).count, 1, "the same id on every register")
        XCTAssertEqual(keychain(backend).string(forKey: KeychainStore.Keys.deviceId), ids.first, "and the Keychain holds it")
    }


    func testDI2_theSignedRegisterIsReadAgainstTheSignedFixture() async throws {
        let fixture = try ContractFixtures.object("register_request_signed.json")
        let fixtureBody = try XCTUnwrap(fixture["body"] as? [String: Any])
        let fixtureHeaders = try XCTUnwrap(fixture["headers"] as? [String: String])
        XCTAssertEqual(Set(fixtureHeaders.keys), Set(Self.fiveHeaders), "the fixture names the five headers")
        XCTAssertEqual(fixtureHeaders["X-KM-Device-Id"], fixtureBody["device_id"] as? String,
                       "the header is the device_id of the body")

        // The fixture itself: the canonical string the SDK builds from its raw body is the fixture's, and the signature
        // of the fixture verifies with the public key of its body.
        let rawBody = Data(try XCTUnwrap(fixture["raw_body"] as? String).utf8)
        let deviceId = try XCTUnwrap(fixtureHeaders["X-KM-Device-Id"])
        let canonical = SecureEnclaveRequestSigner.buildCanonical(
            method: try XCTUnwrap(fixture["method"] as? String), path: try XCTUnwrap(fixture["path"] as? String),
            query: [:], body: rawBody, ts: try XCTUnwrap(Int64(try XCTUnwrap(fixtureHeaders["X-KM-Timestamp"]))),
            nonce: try XCTUnwrap(fixtureHeaders["X-KM-Nonce"]), deviceId: deviceId)
        XCTAssertEqual(canonical, fixture["canonical"] as? String, "the SDK builds the canonical string of the fixture")
        let fixtureKey = try P256.Signing.PublicKey(
            derRepresentation: try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(fixtureBody["signing_public_key"] as? String))))
        let signature = try P256.Signing.ECDSASignature(
            rawRepresentation: try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(fixtureHeaders["X-KM-Signature"]))))
        XCTAssertTrue(fixtureKey.isValidSignature(signature, for: Data(canonical.utf8)), "the fixture verifies")

        // The SDK: the same headers, the same device id in header and body, the same key type.
        let r = try launch(InMemoryKeychainBackend(), MemoryKeys())
        try await r.devices.register(token: "apns-token-di2")
        let hit = try XCTUnwrap(registers().first)
        let sent = try body(hit)
        let id = try XCTUnwrap(sent["device_id"] as? String)
        XCTAssertEqual(Set(hit.headers.keys.filter { $0.hasPrefix("X-KM-") }), Set(fixtureHeaders.keys))
        XCTAssertEqual(hit.headers["X-KM-Sig-Alg"], fixtureHeaders["X-KM-Sig-Alg"])
        XCTAssertEqual(sent["signing_key_type"] as? String, fixtureBody["signing_key_type"] as? String)
        XCTAssertTrue(Set(sent.keys).isSubset(of: Set(fixtureBody.keys)))
        try assertSigned(hit, as: id)
    }


    func testDI3_403DeviceMismatchIsTheGenericHttpErrorAndTheRegisterIsNotRetried() async throws {
        let answer = try ContractFixtures.errorAnswer("error_403_device_mismatch.json")
        let r = try launch(InMemoryKeychainBackend(), MemoryKeys())
        WireStub.script("/v1/devices/register", [.status(answer.status, body: answer.body, headers: answer.headers)])

        do {
            try await r.devices.register(token: "apns-token-di3")
            XCTFail("the register must throw")
        } catch EspressoNotifyError.http(let status, let code, _, _) {
            XCTAssertEqual(status, 403)
            XCTAssertEqual(code, "device_mismatch", "the generic code, not `signature_device_mismatch`")
        } catch {
            XCTFail("got \(error)")
        }
        XCTAssertEqual(registers().count, 1, "a 403 is not tried again")
    }


    func testRI1_aStoredIdWithNoKeyIsANewDeviceBeforeTheFirstSignedRegister() async throws {
        let backend = InMemoryKeychainBackend()
        keychain(backend).set(storedId, forKey: KeychainStore.Keys.deviceId)     // the Keychain outlived the app
        let keys = MemoryKeys()                                                  // the key did not
        let r = try launch(backend, keys)
        XCTAssertEqual(keys.createdCount, 0, "no key yet")

        try await r.devices.register(token: "apns-token-ri1")

        let hit = try XCTUnwrap(registers().first)
        let newId = try XCTUnwrap(try body(hit)["device_id"] as? String)
        XCTAssertNotEqual(newId, storedId, "never the id the server may hold with another key")
        XCTAssertEqual(keys.createdCount, 1, "a key is made for the new id")
        try assertSigned(hit, as: newId)
        XCTAssertEqual(keychain(backend).string(forKey: KeychainStore.Keys.deviceId), newId, "the new id is stored")
        let inStore = await r.store.deviceId
        XCTAssertEqual(inStore, newId)

        // The next launch: the id and the key are both there, so the id stays.
        let second = try launch(backend, keys)
        try await second.devices.register(token: "apns-token-ri1")
        let again = try XCTUnwrap(registers().last)
        try assertSigned(again, as: newId)
        XCTAssertEqual(keys.createdCount, 1, "no second key")
    }


    func testRI2_aStoredIdWithItsKeyIsKept() async throws {
        let backend = InMemoryKeychainBackend()
        keychain(backend).set(storedId, forKey: KeychainStore.Keys.deviceId)
        let keys = MemoryKeys()
        try makeKey(keys)
        let r = try launch(backend, keys)

        try await r.devices.register(token: "apns-token-ri2")

        try assertSigned(try XCTUnwrap(registers().first), as: storedId)
        XCTAssertEqual(keys.createdCount, 1, "the key of the device, no new one")
        XCTAssertEqual(keychain(backend).string(forKey: KeychainStore.Keys.deviceId), storedId)
    }


    func testRI3_afterAWipeWhoseEraseWasNotConfirmedTheIdAndTheKeyAreKeptTogether() async throws {
        let backend = InMemoryKeychainBackend()
        let keys = MemoryKeys()
        let r = try launch(backend, keys)
        try await r.devices.register(token: "apns-token-ri3")
        let id = try XCTUnwrap(try body(try XCTUnwrap(registers().first))["device_id"] as? String)
        WireStub.script("/v1/devices", [.status(500)])

        EspressoNotify.wipeLocalData()
        await r.devices.eraseGate.settled()
        XCTAssertEqual(erases().count, 1)
        XCTAssertTrue(keys.hasKey, "the key stayed")
        XCTAssertEqual(keychain(backend).string(forKey: KeychainStore.Keys.deviceId), id, "and so did the id")

        // The app opens again: the id has its key, so no new id is made.
        let second = try launch(backend, keys)
        try await second.devices.register(token: "apns-token-ri3b")
        let hit = try XCTUnwrap(registers().last)
        try assertSigned(hit, as: id)
        XCTAssertEqual(keys.createdCount, 1, "no new key: the kept key signs")
        XCTAssertEqual(erases().count, 1, "no second erase")
    }


    func testRI4_afterAConfirmedEraseTheIdAndTheKeyAreNewTogetherAndTheIdStaysFromThenOn() async throws {
        let backend = InMemoryKeychainBackend()
        let keys = MemoryKeys()
        let r = try launch(backend, keys)
        try await r.devices.register(token: "apns-token-ri4")
        let oldId = try XCTUnwrap(try body(try XCTUnwrap(registers().first))["device_id"] as? String)
        WireStub.script("/v1/devices", [.status(204)])

        EspressoNotify.wipeLocalData()
        await r.devices.eraseGate.settled()
        XCTAssertFalse(keys.hasKey, "the key went with the id")
        let newId = try XCTUnwrap(keychain(backend).string(forKey: KeychainStore.Keys.deviceId))
        XCTAssertNotEqual(newId, oldId)

        try await r.devices.register(token: "apns-token-ri4b")
        let hit = try XCTUnwrap(registers().last)
        try assertSigned(hit, as: newId)
        XCTAssertEqual(keys.createdCount, 2, "a new key for the new device")

        let second = try launch(backend, keys)
        try await second.devices.register(token: "apns-token-ri4b")
        try assertSigned(try XCTUnwrap(registers().last), as: newId)
        XCTAssertEqual(keys.createdCount, 2)
    }


    private func deviceKeychain() -> DeviceInfoKeychain {
        DeviceInfoKeychain(service: "com.espresso.test.\(UUID().uuidString)", backend: InMemoryKeychainBackend())
    }

    func testRI5a_noKeyMakesANewIdThatIsStoredAndNeverTheStoredOne() {
        let keychain = deviceKeychain()
        keychain.set(storedId, forKey: DeviceInfoKeychain.deviceIdKey)

        let info = DeviceInfo.current(keychain: keychain, signingKey: { .absent })

        XCTAssertNotEqual(info.deviceId, storedId)
        XCTAssertTrue((1...128).contains(info.deviceId.count))
        XCTAssertEqual(keychain.string(forKey: DeviceInfoKeychain.deviceIdKey), info.deviceId)
        let next = DeviceInfo.current(keychain: keychain, signingKey: { .present })
        XCTAssertEqual(next.deviceId, info.deviceId, "stable once the key is there")
    }

    func testRI5b_aKeyAKeyThatCannotBeReadNoSigningOrAnOverrideKeepTheStoredId() {
        for (name, look) in [("present", { SigningKeyPresence.present } as (() -> SigningKeyPresence)?),
                             ("unknown", { SigningKeyPresence.unknown }),
                             ("signing off", nil)] {
            let keychain = deviceKeychain()
            keychain.set(storedId, forKey: DeviceInfoKeychain.deviceIdKey)
            XCTAssertEqual(DeviceInfo.current(keychain: keychain, signingKey: look).deviceId, storedId, name)
            XCTAssertEqual(keychain.string(forKey: DeviceInfoKeychain.deviceIdKey), storedId, name)
        }
        let keychain = deviceKeychain()
        keychain.set(storedId, forKey: DeviceInfoKeychain.deviceIdKey)
        let overridden = DeviceInfo.current(overrides: DeviceInfoOverrides(deviceId: "chosen-by-the-app"),
                                            keychain: keychain, signingKey: { .absent })
        XCTAssertEqual(overridden.deviceId, "chosen-by-the-app", "the id the app chose wins")
    }

    func testRI5c_aFirstRunMakesTheIdWithoutLookingForTheKey() {
        let keychain = deviceKeychain()
        let asked = LockedValue(0)
        let info = DeviceInfo.current(keychain: keychain, signingKey: { asked.withLock { $0 += 1 }; return .absent })
        XCTAssertEqual(asked.withLock { $0 }, 0, "a first run has no stored id to doubt")
        XCTAssertEqual(keychain.string(forKey: DeviceInfoKeychain.deviceIdKey), info.deviceId)
    }

    func testRI5d_whileConsentIsMissingNothingIsWrittenAndTheOldIdGoes() {
        let keychain = deviceKeychain()
        keychain.set(storedId, forKey: DeviceInfoKeychain.deviceIdKey)

        let info = DeviceInfo.current(keychain: keychain, persist: false, signingKey: { .absent })

        XCTAssertNotEqual(info.deviceId, storedId)
        XCTAssertNil(keychain.string(forKey: DeviceInfoKeychain.deviceIdKey), "the SDK keeps nothing; consent writes the id of this run")
    }
}
