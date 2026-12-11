// `EspressoConfig.attestAfterRegister`: one attestation after a successful registration.
//
//   - off by default: a registration sends no attestation request
//   - on: the registration returns, then the chain runs once; a second registration of the same device does not repeat it
//   - consent missing: the registration is refused and nothing is attested
//   - the SDK disabled: nothing is attested
//   - a failure never throws, logs one fixed warning without the text of the error, and the next registration tries again

import XCTest
@testable import EspressoNotify

private final class FakeAttestService: AppAttestServicing, @unchecked Sendable {
    var isSupported = true
    func generateKey() async throws -> String { "a2V5LTE=" }
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data { Data([0xA3, 0x01]) }
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data { Data() }
}

final class AttestAfterRegisterTests: XCTestCase {

    private let registerPath = "/v1/devices/register"
    private let challengePath = "/v1/attest/challenge"
    private let verifyPath = "/v1/attest/verify"
    private let token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"
    private var backend: InMemoryKeychainBackend!

    override func setUp() {
        super.setUp()
        WireStub.reset()
        EspressoNotify.runtime = nil
        backend = InMemoryKeychainBackend()
    }

    override func tearDown() {
        EspressoNotify.runtime = nil
        EspressoLog.sink = nil
        EspressoLog.level = .error
        WireStub.reset()
        super.tearDown()
    }

    private func start(afterRegister: Bool, requireConsent: Bool = false, logLevel: EspressoNotifyLogLevel = .error) throws {
        try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_abc123", requireConsent: requireConsent, logLevel: logLevel, signingEnabled: true,
                           attestAfterRegister: afterRegister),
            keychainBackend: backend, sessionConfiguration: WireStub.sessionConfiguration, appAttestService: FakeAttestService())
    }

    private func scriptRegister(_ times: Int = 1) throws {
        let ok = try WireStub.Reply.status(200, body: ContractFixtures.body("register_response.json"))
        WireStub.script(registerPath, Array(repeating: ok, count: times))
    }

    private func scriptAttest(verify: WireStub.Reply? = nil) throws {
        WireStub.script(challengePath, [try .status(200, body: ContractFixtures.body("attest_challenge_response.json"))])
        WireStub.script(verifyPath, [try verify ?? .status(200, body: ContractFixtures.body("attest_verify_response.json"))])
    }

    private func paths() -> [String] { WireStub.allHits.map(\.path) }

    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    func testAR1_offByDefaultSendsNoAttestation() async throws {
        XCTAssertFalse(EspressoConfig(projectId: "pk_test_abc123").attestAfterRegister)
        try start(afterRegister: false)
        try scriptRegister()
        try await EspressoNotify.devices.register(token: token)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(paths(), [registerPath])
    }

    func testAR2_onAttestsOncePerDeviceAfterTheRegistrationReturned() async throws {
        try start(afterRegister: true)
        try scriptRegister(2)
        try scriptAttest()
        try await EspressoNotify.devices.register(token: token)
        try await waitFor("the verify request") { paths().contains(verifyPath) }
        XCTAssertEqual(paths(), [registerPath, challengePath, verifyPath], "the registration went first")

        try await EspressoNotify.devices.register(token: token)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(paths(), [registerPath, challengePath, verifyPath, registerPath], "attested already: no second chain")
    }

    func testAR3_withConsentMissingNothingIsAttested() async throws {
        try start(afterRegister: true, requireConsent: true)
        try scriptRegister()
        try scriptAttest()
        do { try await EspressoNotify.devices.register(token: token); XCTFail("must throw") }
        catch EspressoNotifyError.consentRequired { /* expected */ }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(paths(), [])
    }

    func testAR4_aDisabledSdkAttestsNothing() async throws {
        try start(afterRegister: true)
        try scriptRegister()
        try scriptAttest()
        await EspressoNotify.disableSDK()
        WireStub.reset()
        try scriptRegister()
        try scriptAttest()
        _ = try? await EspressoNotify.devices.register(token: token)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(paths().contains(challengePath))
        XCTAssertFalse(paths().contains(verifyPath))
    }

    func testAR5_aFailureNeverThrowsLogsOneFixedWarningAndTheNextRegistrationTriesAgain() async throws {
        let lines = LockedValue<[String]>([])
        try start(afterRegister: true, logLevel: .warn)
        EspressoLog.sink = { level, text in if level == .warn { lines.withLock { $0.append(text) } } }
        try scriptRegister(2)
        WireStub.script(challengePath, [
            try .status(200, body: ContractFixtures.body("attest_challenge_response.json")),
            try .status(200, body: ContractFixtures.body("attest_challenge_response.json")),
        ])
        WireStub.script(verifyPath, [
            try .status(401, body: ContractFixtures.errorAnswer("error_401_attestation_failed.json").body),
            try .status(200, body: ContractFixtures.body("attest_verify_response.json")),
        ])

        try await EspressoNotify.devices.register(token: token)   // does not throw
        try await waitFor("the first warning") { lines.withLock { $0.count } == 1 }
        XCTAssertEqual(lines.withLock { $0 }, ["attestation_failed"], "a fixed text, never the text of the error")

        try await EspressoNotify.devices.register(token: token)
        try await waitFor("the second chain") { paths().filter { $0 == verifyPath }.count == 2 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(lines.withLock { $0.count }, 1, "the retry succeeded: no new warning")
    }
}

// feature: security.attestation
