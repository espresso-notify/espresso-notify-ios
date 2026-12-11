// EspressoNotify.attest(): the App Attest chain against the backend contract.
//
//   - success: challenge, key, attestation bound to SHA-256(challenge), verify with the contract body
//   - unsupported (simulator, no App Attest): the typed error, nothing sent
//   - the server refuses: 401 attestation_failed, 503, 412, 409 reach the app as typed errors
//   - the plan lacks attestation (402 feature_not_available): a typed "unavailable", not a failure
//   - the key: kept after a server outage, thrown away after a failure, a new one after a success
//   - the gates: not initialized, disabled, consent, signing, not registered
//   - the proof is bound to the device and its signing key: the hash of challenge, device id and kid
//
// The challenge and verdict are the generated fixtures attest_challenge_response.json and
// attest_verify_response.json; the refusals are error_401_attestation_failed.json and
// error_503_attestation_provider_unavailable.json. DCAppAttestService is a fake; the real device is exercised on hardware.

import XCTest
import CryptoKit
@testable import EspressoNotify

private final class FakeAppAttest: AppAttestServicing, @unchecked Sendable {
    struct Failure: Error {}
    private let lock = NSLock()
    var isSupported = true
    private(set) var generated = 0
    private(set) var attestedKeys: [String] = []
    private(set) var hashes: [Data] = []
    var generateError: Error?
    var attestError: Error?
    let attestationBytes = Data([0xA3, 0x63, 0x66, 0x6D, 0x74, 0x6F, 0x61, 0x70, 0x70, 0x6C, 0x65, 0x2D, 0x61, 0x70, 0x70, 0x61, 0x74, 0x74, 0x65, 0x73, 0x74, 0xFB])

    func generateKey() async throws -> String {
        try lock.withLock {
            if let generateError { throw generateError }
            generated += 1
            return Data(SHA256.hash(data: Data("key-\(generated)".utf8))).base64EncodedString()
        }
    }
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data {
        try lock.withLock {
            attestedKeys.append(keyId)
            hashes.append(clientDataHash)
            if let attestError { throw attestError }
            return attestationBytes
        }
    }
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data { Data() }
}

final class AppAttestTests: XCTestCase {

    private let challengePath = "/v1/attest/challenge"
    private let verifyPath = "/v1/attest/verify"
    private let token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"

    private var fake: FakeAppAttest!
    private var backend: InMemoryKeychainBackend!

    override func setUp() {
        super.setUp()
        WireStub.reset()
        EspressoNotify.runtime = nil
        fake = FakeAppAttest()
        backend = InMemoryKeychainBackend()
    }

    override func tearDown() {
        EspressoNotify.runtime = nil
        WireStub.reset()
        super.tearDown()
    }

    @discardableResult
    private func start(signing: Bool = true, requireConsent: Bool = false, registered: Bool = true) async throws -> String {
        try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_abc123", requireConsent: requireConsent, signingEnabled: signing),
            keychainBackend: backend, sessionConfiguration: WireStub.sessionConfiguration, appAttestService: fake)
        let store = EspressoNotify.runtime!.store
        if registered { await store.setLastToken(token) }
        return await store.deviceId ?? ""
    }

    private func script(verify: WireStub.Reply? = nil, challenge: WireStub.Reply? = nil) throws {
        WireStub.script(challengePath, [try challenge ?? .status(200, body: ContractFixtures.body("attest_challenge_response.json"))])
        WireStub.script(verifyPath, [try verify ?? .status(200, body: ContractFixtures.body("attest_verify_response.json"))])
    }

    private func answer(_ fixture: String) throws -> WireStub.Reply {
        let e = try ContractFixtures.errorAnswer(fixture)
        return .status(e.status, body: e.body)
    }


    func testAA1_theChainSendsTheContractBodiesAndBindsTheChallenge() async throws {
        let deviceId = try await start()
        try script()

        let result = try await EspressoNotify.attest()

        XCTAssertEqual(result, EspressoNotify.Attestation(attested: true, environment: "production"))
        XCTAssertEqual(WireStub.allHits.map(\.path), [challengePath, verifyPath])

        let challenge = try ContractFixtures.object("attest_challenge_response.json")["body"] as! [String: Any]
        let challengeString = challenge["challenge"] as! String
        let challengeHit = WireStub.allHits[0]
        XCTAssertEqual(challengeHit.method, "POST")
        XCTAssertEqual(challengeHit.json?["device_id"] as? String, deviceId)

        // The backend hashes the UTF-8 bytes of the challenge it issued, a line feed, the device id, a line feed and
        // the kid of the signing key (lowercase hex SHA-256 of its SPKI DER bytes); the nonce of the attestation is
        // bound to that hash (testAA7 checks the hash against the fixture the Go backend and the React Native SDK share).
        let publicKey = try XCTUnwrap(EspressoNotify.runtime?.signer?.getPublicKeyBase64())
        let kid = SHA256.hash(data: try XCTUnwrap(Data(base64Encoded: publicKey))).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(kid.count, 64)
        XCTAssertEqual(fake.hashes, [Data(SHA256.hash(data: Data("\(challengeString)\n\(deviceId)\n\(kid)".utf8)))])

        let verify = try XCTUnwrap(WireStub.allHits[1].json)
        XCTAssertEqual(Set(verify.keys), ["device_id", "provider", "challenge", "key_id", "attestation"])
        XCTAssertEqual(verify["device_id"] as? String, deviceId)
        XCTAssertEqual(verify["provider"] as? String, "apple-appattest")
        // The name that travels is one the server accepts, from the list every SDK shares.
        XCTAssertTrue(try ParityConstants.attestationProviders().contains(try XCTUnwrap(verify["provider"] as? String)))
        XCTAssertEqual(verify["challenge"] as? String, challengeString, "the challenge goes back exactly as issued")
        XCTAssertEqual(verify["key_id"] as? String, fake.attestedKeys.first, "the key id the device made, in standard base64")
        XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(verify["attestation"] as? String)), fake.attestationBytes)
        XCTAssertNotNil(Data(base64Encoded: try XCTUnwrap(verify["key_id"] as? String)), "the server decodes it as base64")

        // The two routes are the bootstrap: never signed.
        for hit in WireStub.allHits {
            XCTAssertNil(hit.headers["X-KM-Signature"], hit.path)
            XCTAssertEqual(hit.headers["Authorization"], "Bearer pk_test_abc123")
        }
    }


    func testAA2_aDeviceWithoutAppAttestReportsItBeforeSendingAnything() async throws {
        fake.isSupported = false
        try await start()
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.attestationUnavailable(let reason) { XCTAssertEqual(reason, "app_attest_unsupported") }
        XCTAssertEqual(WireStub.allHits.count, 0)
        XCTAssertEqual(fake.generated, 0)

        // Even before the device registered or when signing is off: the first answer is the device's.
        EspressoNotify.runtime = nil
        try await start(signing: false, registered: false)
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.attestationUnavailable { /* expected */ }
    }


    func testAA3_theServerRefusesWithATypedError() async throws {
        try await start()
        let failed = try ContractFixtures.errorAnswer("error_401_attestation_failed.json")
        try script(verify: answer("error_401_attestation_failed.json"))
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.http(let status, let code, _, let path) {
            XCTAssertEqual(status, failed.status)
            XCTAssertEqual(code, failed.bodyObject["code"] as? String)
            XCTAssertEqual(path, verifyPath)
        }

        try script(verify: answer("error_503_attestation_provider_unavailable.json"))
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.http(let status, let code, _, _) {
            XCTAssertEqual(status, 503)
            XCTAssertEqual(code, "attestation_provider_unavailable")
        }

        try script(verify: .status(412, body: Data(#"{"error":"attestation_not_configured"}"#.utf8)))
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.http(let status, let code, _, _) {
            XCTAssertEqual(status, 412); XCTAssertEqual(code, "attestation_not_configured")
        }

        try script(verify: .status(409, body: Data(#"{"error":"device_not_registered"}"#.utf8)))
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.http(let status, let code, _, _) {
            XCTAssertEqual(status, 409); XCTAssertEqual(code, "device_not_registered")
        }
    }


    func testAA4_aPlanWithoutAttestationIsAnUnavailableDeviceNotAFailure() async throws {
        try await start()
        let body = Data(#"{"error":"feature_not_available","feature":"device_attestation","code":"feature_not_available"}"#.utf8)
        // At the challenge: nothing was asked of the device.
        try script(challenge: .status(402, body: body))
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.attestationUnavailable(let reason) { XCTAssertEqual(reason, "feature_not_available") }
        XCTAssertEqual(fake.generated, 0)
        XCTAssertEqual(WireStub.hits(to: verifyPath).count, 0)

        // At the verify.
        WireStub.reset()
        try script(verify: .status(402, body: body))
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.attestationUnavailable(let reason) { XCTAssertEqual(reason, "feature_not_available") }
        // Not retried: one challenge, one verify.
        XCTAssertEqual(WireStub.allHits.map(\.path), [challengePath, verifyPath])
    }


    func testAA5_theKeyIsKeptAfterAServerOutageAndThrownAwayAfterAFailure() async throws {
        try await start()
        // Apple's servers are down: the key is not spent, the next try uses it.
        fake.attestError = EspressoNotifyError.attestationUnavailable("app_attest_server_unavailable")
        try script()
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.attestationUnavailable(let reason) { XCTAssertEqual(reason, "app_attest_server_unavailable") }
        XCTAssertEqual(fake.generated, 1)
        XCTAssertEqual(WireStub.hits(to: verifyPath).count, 0, "nothing to verify")

        fake.attestError = nil
        try script()
        _ = try await EspressoNotify.attest()
        XCTAssertEqual(fake.generated, 1, "the same key")
        XCTAssertEqual(fake.attestedKeys.count, 2)
        XCTAssertEqual(fake.attestedKeys[0], fake.attestedKeys[1])

        // A failure of the attestation itself burns the key.
        fake.attestError = FakeAppAttest.Failure()
        try script()
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.attestationUnavailable(let reason) { XCTAssertEqual(reason, "app_attest_failed") }
        fake.attestError = nil
        try script()
        _ = try await EspressoNotify.attest()
        XCTAssertEqual(fake.generated, 3, "a new key after the failed attestation and after the success before it")
    }

    func testAA5b_aNewKeyAfterEverySuccess() async throws {
        try await start()
        try script(); _ = try await EspressoNotify.attest()
        try script(); _ = try await EspressoNotify.attest()
        XCTAssertEqual(fake.generated, 2)
        XCTAssertNotEqual(fake.attestedKeys[0], fake.attestedKeys[1], "Apple attests a key once")
        XCTAssertNil(EspressoNotify.runtime?.keychainStore.string(forKey: KeychainStore.Keys.appAttestKeyId))
    }

    func testAA5c_aDeviceThatCannotMakeAKeyIsUnavailable() async throws {
        try await start()
        fake.generateError = FakeAppAttest.Failure()
        try script()
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.attestationUnavailable(let reason) { XCTAssertEqual(reason, "app_attest_failed") }
        XCTAssertEqual(WireStub.hits(to: verifyPath).count, 0)
    }


    func testAA6_theGatesAnswerBeforeAnyRequest() async throws {
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") } catch EspressoNotifyError.notInitialized {}

        try await start()
        await EspressoNotify.disableSDK()
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") } catch EspressoNotifyError.sdkDisabled {}
        await EspressoNotify.enableSDK()

        EspressoNotify.runtime = nil
        try await start(signing: false)
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.invalidArgument(let reason) { XCTAssertTrue(reason.contains("signingEnabled")) }

        EspressoNotify.runtime = nil
        try await start(registered: false)
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") }
        catch EspressoNotifyError.invalidArgument(let reason) { XCTAssertTrue(reason.contains("not registered")) }

        EspressoNotify.runtime = nil
        try await start(requireConsent: true)
        do { _ = try await EspressoNotify.attest(); XCTFail("must throw") } catch EspressoNotifyError.consentRequired {}

        XCTAssertEqual(WireStub.allHits.count, 0)
        XCTAssertEqual(fake.generated, 0)
    }
}


/// A signing key that answers the public key of the fixture (or none).
private struct FixtureSigningKey: SigningKeyProviding {
    let publicKey: String
    func getPublicKeyBase64() throws -> String { publicKey }
}

private struct NoSigningKey: SigningKeyProviding {
    struct Absent: Error {}
    func getPublicKeyBase64() throws -> String { throw Absent() }
}

extension AppAttestTests {

    private struct BoundNonceFixture: Decodable {
        struct Case: Decodable { let name: String; let kid: String; let client_data_hash: String }
        let challenge: String
        let device_id: String
        let signing_public_key: String
        let cases: [Case]
    }

    private func boundNonceFixture() throws -> BoundNonceFixture {
        let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/parity/attest_bound_nonce.json")
        return try JSONDecoder().decode(BoundNonceFixture.self, from: Data(contentsOf: url))
    }

    /// Runs the whole chain of a provider that holds `signingKey`, with the challenge of the fixture, and returns the
    /// client data hash the fake App Attest service was handed.
    private func hashGiven(to signingKey: (any SigningKeyProviding)?, fixture: BoundNonceFixture) async throws -> Data {
        try await start()
        let runtime = try XCTUnwrap(EspressoNotify.runtime)
        WireStub.script(challengePath, [.status(200, body: Data(#"{"challenge":"\#(fixture.challenge)","expires_in_seconds":300}"#.utf8))])
        WireStub.script(verifyPath, [try .status(200, body: ContractFixtures.body("attest_verify_response.json"))])
        let provider = AppAttestProvider(service: fake, transport: runtime.transport, keychain: runtime.keychainStore, signingKey: signingKey)

        _ = try await provider.attest(deviceId: fixture.device_id)

        XCTAssertEqual(fake.hashes.count, 1)
        return try XCTUnwrap(fake.hashes.first)
    }

    func testAA7_theHashOfAnEcdsaKeyIsTheHashOfTheFixtureTheBackendAndReactNativeShare() async throws {
        let fixture = try boundNonceFixture()
        let expected = try XCTUnwrap(fixture.cases.first { $0.name == "ecdsa_p256" })

        let hash = try await hashGiven(to: FixtureSigningKey(publicKey: fixture.signing_public_key), fixture: fixture)

        XCTAssertEqual(hash.base64EncodedString(), expected.client_data_hash)
        // and the definition, derived here from the DER bytes of the fixture key
        let kid = SHA256.hash(data: try XCTUnwrap(Data(base64Encoded: fixture.signing_public_key))).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(kid, expected.kid)
        XCTAssertEqual(hash, Data(SHA256.hash(data: Data("\(fixture.challenge)\n\(fixture.device_id)\n\(kid)".utf8))))
    }

    func testAA7_theKidIsEmptyWhenTheSdkHasNoSigningKey() async throws {
        let fixture = try boundNonceFixture()
        let expected = try XCTUnwrap(fixture.cases.first { $0.name == "hmac" })
        XCTAssertEqual(expected.kid, "")

        let withoutProvider = try await hashGiven(to: nil, fixture: fixture)
        XCTAssertEqual(withoutProvider.base64EncodedString(), expected.client_data_hash)

        EspressoNotify.runtime = nil
        WireStub.reset()
        fake = FakeAppAttest()
        let failing = try await hashGiven(to: NoSigningKey(), fixture: fixture)
        XCTAssertEqual(failing.base64EncodedString(), expected.client_data_hash, "a key that cannot be read names no kid")
    }

    func testAA7_anotherDeviceIdOrChallengeIsAnotherHash() async throws {
        let fixture = try boundNonceFixture()
        let key = FixtureSigningKey(publicKey: fixture.signing_public_key)
        let one = try await hashGiven(to: key, fixture: fixture)

        EspressoNotify.runtime = nil
        WireStub.reset()
        fake = FakeAppAttest()
        try await start()
        let runtime = try XCTUnwrap(EspressoNotify.runtime)
        WireStub.script(challengePath, [.status(200, body: Data(#"{"challenge":"\#(fixture.challenge)","expires_in_seconds":300}"#.utf8))])
        WireStub.script(verifyPath, [try .status(200, body: ContractFixtures.body("attest_verify_response.json"))])
        let provider = AppAttestProvider(service: fake, transport: runtime.transport, keychain: runtime.keychainStore, signingKey: key)
        _ = try await provider.attest(deviceId: "another-device")

        XCTAssertNotEqual(try XCTUnwrap(fake.hashes.first), one)
    }
}

// feature: security.attestation
