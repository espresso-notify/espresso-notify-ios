// The register is signed.
//
// The real SecureEnclaveRequestSigner runs behind the real SigningTransportWrapper and EspressoTransport,
// over a key that lives in memory (SigningKeyStore), against a recording URL stub. In a project that
// requires signing, the server checks the first register of a new device against the public key its
// own body carries.
//
//   - first run: the key is made before the register; the request carries the five X-KM-* headers,
//     X-KM-Device-Id is the body's device_id and the signature over the canonical string of that
//     request verifies with the body's signing_public_key
//   - /v1/attest/challenge stays unsigned, and asks for no key
//   - no key can be made: the register goes unsigned, with no public key, and identify is not sent
//   - a key that cannot sign: the register goes unsigned all the same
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
    private let broken: Broken?

    enum Broken { case cannotMake, cannotSign }

    init(broken: Broken? = nil) { self.broken = broken }

    var createdCount: Int { lock.withLock { made } }

    var store: SigningKeyStore {
        SigningKeyStore(
            find: { self.lock.withLock { self.key } },
            create: { try self.make() })
    }

    private func make() throws -> SecKey {
        if broken == .cannotMake { throw SigningError.keyGenerationFailed("no key on this device") }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false],
        ]
        var error: Unmanaged<CFError>?
        guard var made = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw SigningError.keyGenerationFailed("test key")
        }
        // A public key refuses to sign: the key exports and the signature fails.
        if broken == .cannotSign, let publicKey = SecKeyCopyPublicKey(made) { made = publicKey }
        lock.withLock { key = made; self.made += 1 }
        return made
    }
}

final class SignedRegisterTests: XCTestCase {

    private static let fiveHeaders = ["X-KM-Device-Id", "X-KM-Timestamp", "X-KM-Nonce", "X-KM-Signature", "X-KM-Sig-Alg"]
    private let deviceId = "device-first-run-1"

    override func setUp() {
        super.setUp()
        WireStub.reset()
    }

    override func tearDown() {
        WireStub.reset()
        super.tearDown()
    }

    private struct Rig {
        let transport: EspressoTransport
        let store: EspressoStore
        let devices: EspressoNotifyDevices
    }

    private func makeRig(_ keys: MemoryKeys) throws -> Rig {
        let signer = SecureEnclaveRequestSigner(deviceId: deviceId, keyStore: keys.store)
        let transport = try EspressoTransport(config: EspressoConfig(projectId: "pk_test_signing"),
                                              sessionConfiguration: WireStub.sessionConfiguration)
        _ = SigningTransportWrapper(base: transport, signer: signer)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_signed_register_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = EspressoStore(transport: transport, container: dir)
        let devices = EspressoNotifyDevices(
            transport: transport, store: store,
            deviceInfo: DeviceInfo(deviceId: deviceId, appVersion: "1.0", osVersion: "17.0", timezone: "UTC", locale: "en-US"),
            signer: signer)
        WireStub.script("/v1/devices/register", [.status(200, body: try ContractFixtures.body("register_response.json"))])
        return Rig(transport: transport, store: store, devices: devices)
    }


    func testSR1_theFirstRegisterIsSignedWithTheKeyItsBodyCarries() async throws {
        let keys = MemoryKeys()
        let rig = try makeRig(keys)
        XCTAssertEqual(keys.createdCount, 0, "first run: no key yet")

        try await rig.devices.register(token: "token-first-run")

        let hit = try XCTUnwrap(WireStub.hits(to: "/v1/devices/register").first)
        for header in Self.fiveHeaders { XCTAssertNotNil(hit.headers[header], header) }
        let body = try XCTUnwrap(hit.json)
        XCTAssertEqual(body["device_id"] as? String, deviceId)
        XCTAssertEqual(hit.headers["X-KM-Device-Id"], body["device_id"] as? String)
        XCTAssertEqual(hit.headers["X-KM-Sig-Alg"], "ES256")
        XCTAssertEqual(body["signing_key_type"] as? String, "ecdsa_p256")
        XCTAssertEqual(keys.createdCount, 1, "one key: the body's is the one that signs")

        let spki = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(body["signing_public_key"] as? String)))
        let publicKey = try P256.Signing.PublicKey(derRepresentation: spki)
        let canonical = SecureEnclaveRequestSigner.buildCanonical(
            method: "POST", path: "/v1/devices/register", query: [:], body: try XCTUnwrap(hit.body),
            ts: try XCTUnwrap(Int64(try XCTUnwrap(hit.headers["X-KM-Timestamp"]))),
            nonce: try XCTUnwrap(hit.headers["X-KM-Nonce"]), deviceId: deviceId)
        let raw = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(hit.headers["X-KM-Signature"])))
        XCTAssertTrue(publicKey.isValidSignature(
            try P256.Signing.ECDSASignature(rawRepresentation: raw), for: Data(canonical.utf8)))
    }


    func testSR2_theAttestationCallsStayUnsigned() async throws {
        let keys = MemoryKeys()
        let rig = try makeRig(keys)

        try await rig.transport.send(
            EspressoRequest(method: "POST", path: "/v1/attest/challenge", body: Data("{}".utf8)), op: "attest")

        let hit = try XCTUnwrap(WireStub.hits(to: "/v1/attest/challenge").first)
        for header in Self.fiveHeaders { XCTAssertNil(hit.headers[header], header) }
        XCTAssertEqual(keys.createdCount, 0)
    }


    func testSR3_withNoKeyTheRegisterGoesUnsignedAndIdentifyIsNotSent() async throws {
        let rig = try makeRig(MemoryKeys(broken: .cannotMake))

        try await rig.devices.register(token: "token-no-key")

        let hit = try XCTUnwrap(WireStub.hits(to: "/v1/devices/register").first)
        for header in Self.fiveHeaders { XCTAssertNil(hit.headers[header], header) }
        XCTAssertEqual(hit.json?["device_id"] as? String, deviceId)
        XCTAssertNil(hit.json?["signing_public_key"])
        XCTAssertNil(hit.json?["signing_key_type"])

        do {
            try await rig.devices.identify(externalId: "user-1001")
            XCTFail("identify must throw")
        } catch {
            guard case EspressoNotifyError.signingUnavailable = error else { return XCTFail("got \(error)") }
        }
        XCTAssertEqual(WireStub.allHits.map(\.path), ["/v1/devices/register"], "identify never left")
    }


    func testSR4_withAKeyThatCannotSignTheRegisterGoesUnsigned() async throws {
        let rig = try makeRig(MemoryKeys(broken: .cannotSign))

        try await rig.devices.register(token: "token-broken-key")

        let hit = try XCTUnwrap(WireStub.hits(to: "/v1/devices/register").first)
        for header in Self.fiveHeaders { XCTAssertNil(hit.headers[header], header) }
        do {
            try await rig.devices.identify(externalId: "user-1001")
            XCTFail("identify must throw")
        } catch {
            guard case EspressoNotifyError.signingUnavailable = error else { return XCTFail("got \(error)") }
        }
        XCTAssertEqual(WireStub.allHits.map(\.path), ["/v1/devices/register"])
    }
}
