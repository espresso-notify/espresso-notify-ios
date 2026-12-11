// Pinning over the validated chain.
//
//   - the SPKI hash of a certificate is read from the certificate: EC P-256, EC P-384, RSA-3072
//   - any certificate of the chain may match a pin: leaf, intermediate or root
//   - the decision over a real SecTrust: leaf, intermediate, root and missing pins; an invalid chain
//   - malformed DER gives nil, never a crash
//   - requirePinning refuses a request before the network while no pin is configured
//   - plain http is refused outside a debug build
//
// The certificates and the expected pins are in Support/PinTestPKI.swift (made with openssl).

import XCTest
import Security
@testable import EspressoNotify

final class PinningChainTests: XCTestCase {


    func testPC1_theSpkiHashIsReadFromTheCertificateForEveryKeyType() {
        XCTAssertEqual(PinningDelegate.spkiSha256Base64(certificateDER: PinTestPKI.root), PinTestPKI.rootPin, "EC P-256")
        XCTAssertEqual(PinningDelegate.spkiSha256Base64(certificateDER: PinTestPKI.inter), PinTestPKI.interPin,
                       "EC P-384: the old code gave a wrong hash for it")
        XCTAssertEqual(PinningDelegate.spkiSha256Base64(certificateDER: PinTestPKI.leaf), PinTestPKI.leafPin,
                       "RSA-3072: the old code gave a wrong hash for it")
    }


    func testPC2_anyCertificateOfTheChainMayMatch() {
        let chain = [PinTestPKI.leaf, PinTestPKI.inter, PinTestPKI.root]
        for pin in [PinTestPKI.leafPin, PinTestPKI.interPin, PinTestPKI.rootPin] {
            XCTAssertTrue(PinningDelegate.chainMatches(chain, pins: [pin]), pin)
        }
        // A backup pin next to the live one.
        XCTAssertTrue(PinningDelegate.chainMatches(chain, pins: [PinTestPKI.strangerPin, PinTestPKI.interPin]))
        // The "sha256/" prefix of an Android config is tolerated by the delegate's normaliser.
        let delegatePins = Set(["sha256/" + PinTestPKI.interPin].map(PinningDelegate.normalisePin))
        XCTAssertTrue(PinningDelegate.chainMatches(chain, pins: delegatePins))
    }

    func testPC2b_aPinOfNoCertificateOfTheChainDoesNotMatch() {
        let chain = [PinTestPKI.leaf, PinTestPKI.inter, PinTestPKI.root]
        XCTAssertFalse(PinningDelegate.chainMatches(chain, pins: [PinTestPKI.strangerPin]))
        XCTAssertFalse(PinningDelegate.chainMatches(chain, pins: []))
        XCTAssertFalse(PinningDelegate.chainMatches([], pins: [PinTestPKI.leafPin]))
        XCTAssertFalse(PinningDelegate.chainMatches(chain, pins: [String(PinTestPKI.leafPin.dropLast())]), "a near miss")
        // The leaf pin does not match a chain that does not hold the leaf.
        XCTAssertFalse(PinningDelegate.chainMatches([PinTestPKI.inter, PinTestPKI.root], pins: [PinTestPKI.leafPin]))
    }


    private func decide(_ trust: SecTrust, pins: [String]) -> URLSession.AuthChallengeDisposition {
        PinningDelegate(pins: pins, host: "api.pintest.example").disposition(for: trust).disposition
    }

    func testPC3_aValidChainWithALeafAnIntermediateOrARootPinIsAccepted() {
        for (name, pin) in [("leaf", PinTestPKI.leafPin), ("intermediate", PinTestPKI.interPin), ("root", PinTestPKI.rootPin)] {
            let result = PinningDelegate(pins: [pin], host: "api.pintest.example").disposition(for: PinTestPKI.trust())
            XCTAssertEqual(result.disposition, .useCredential, "\(name) pin")
            XCTAssertNotNil(result.credential)
        }
    }

    func testPC3b_aValidChainWithoutAMatchingPinIsRefused() {
        XCTAssertEqual(decide(PinTestPKI.trust(), pins: [PinTestPKI.strangerPin]), .cancelAuthenticationChallenge)
        XCTAssertEqual(decide(PinTestPKI.trust(), pins: [PinTestPKI.strangerPin, "not base64 at all"]),
                       .cancelAuthenticationChallenge)
    }

    func testPC3c_aMatchingPinDoesNotRescueAnInvalidChain() {
        // No anchor trusts the root: the chain does not validate, whatever the pin says.
        let untrusted = PinTestPKI.trust(anchors: [])
        XCTAssertEqual(decide(untrusted, pins: [PinTestPKI.leafPin]), .cancelAuthenticationChallenge)
        // Expired: verified in 2060, after the leaf's end of 2048.
        let expired = PinTestPKI.trust(verifyAt: Date(timeIntervalSince1970: 2_840_140_800))
        XCTAssertEqual(decide(expired, pins: [PinTestPKI.leafPin]), .cancelAuthenticationChallenge)
        // Control: the same chain, valid, with the same pin.
        XCTAssertEqual(decide(PinTestPKI.trust(), pins: [PinTestPKI.leafPin]), .useCredential)
    }


    func testPC4_malformedDerIsNilAndNeverCrashes() {
        XCTAssertNil(PinningDelegate.spkiSha256Base64(certificateDER: Data()))
        XCTAssertNil(PinningDelegate.spkiSha256Base64(certificateDER: Data([0x30])))
        XCTAssertNil(PinningDelegate.spkiSha256Base64(certificateDER: Data("not a certificate".utf8)))
        XCTAssertNil(PinningDelegate.spkiSha256Base64(certificateDER: Data([0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])),
                     "a length past the end")
        XCTAssertNil(PinningDelegate.spkiSha256Base64(certificateDER: Data([0x30, 0x03, 0x30, 0x01, 0x00])))
        // Every prefix of a real certificate: nil or a hash, never a trap.
        let leaf = PinTestPKI.leaf
        var found = 0
        for length in 0..<leaf.count where PinningDelegate.spkiSha256Base64(certificateDER: leaf.prefix(length)) != nil { found += 1 }
        XCTAssertEqual(found, 0, "a certificate cut anywhere has no SPKI")
        XCTAssertNotNil(PinningDelegate.spkiSha256Base64(certificateDER: leaf))
    }


    func testPC5_requirePinningRefusesBeforeTheNetworkWhileNoPinIsConfigured() async throws {
        StubURLProtocol.stubbedStatusCode = 200
        StubURLProtocol.stubbedData = Data("{}".utf8)
        StubURLProtocol.stubbedError = nil
        StubURLProtocol.lastRequest = nil
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let refused = try EspressoTransport(
            config: EspressoConfig(projectId: "pk_test_abc123", requirePinning: true), sessionConfiguration: cfg)

        let request = EspressoRequest(method: "POST", path: "/v1/notifications/track", body: Data("{}".utf8))
        do { _ = try await refused.send(request, op: "track"); XCTFail("must throw") }
        catch EspressoNotifyError.pinningNotActive { /* expected */ }
        do { let _: [String: String] = try await refused.sendDecodable(request, op: "track"); XCTFail("must throw") }
        catch EspressoNotifyError.pinningNotActive { /* expected */ }
        XCTAssertNil(StubURLProtocol.lastRequest, "nothing reached the network")

        // With a pin the request goes (the stub has no TLS, so the pin itself is not exercised here).
        let allowed = try EspressoTransport(
            config: EspressoConfig(projectId: "pk_test_abc123", pins: [PinTestPKI.leafPin], requirePinning: true),
            sessionConfiguration: cfg)
        _ = try await allowed.send(request, op: "track")
        XCTAssertNotNil(StubURLProtocol.lastRequest)

        // And the default does not require anything.
        XCTAssertFalse(EspressoConfig(projectId: "pk_test_abc123").requirePinning)
        let plain = try EspressoTransport(config: EspressoConfig(projectId: "pk_test_abc123"), sessionConfiguration: cfg)
        StubURLProtocol.lastRequest = nil
        _ = try await plain.send(request, op: "track")
        XCTAssertNotNil(StubURLProtocol.lastRequest)
    }

    func testPC5b_theQueueDropsWhatPinningRefusedBecauseItIsAnErrorOfTheSdk() {
        XCTAssertEqual(QueueClassifier.classify(EspressoNotifyError.pinningNotActive, endpoint: "/v1/notifications/track", attempt: 1),
                       .drop(status: 0, code: nil))
        XCTAssertTrue(TransportPolicy.pinningAllowsRequest(requirePinning: false, pins: []))
        XCTAssertFalse(TransportPolicy.pinningAllowsRequest(requirePinning: true, pins: []))
        XCTAssertTrue(TransportPolicy.pinningAllowsRequest(requirePinning: true, pins: ["x"]))
    }

    func testPC5c_theExtensionSendsNothingWhenPinningIsRequiredAndThereIsNoPin() async throws {
        let group = "group.test.espresso.pinning.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: group) }
        let defaults = UserDefaults(suiteName: group)!
        defaults.set("https://api.espressonotify.com", forKey: "espresso.baseURL")
        defaults.set("pk_test_abc123", forKey: "espresso.projectId")
        defaults.set(true, forKey: "espresso.requirePinning")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_pin_nse_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let queueFile = dir.appendingPathComponent(NSEQueue.fileName)
        StubURLProtocol.lastRequest = nil
        StubURLProtocol.stubbedStatusCode = 204
        StubURLProtocol.stubbedData = Data()
        StubURLProtocol.stubbedError = nil
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]

        await NSEReceivedReporter.report(
            notificationId: 8123, appGroupId: group, session: URLSession(configuration: cfg),
            pushToken: { _ in "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90" },
            deviceId: { _ in "device-1" }, queueFile: queueFile, signer: { _, _ in nil })
        XCTAssertNil(StubURLProtocol.lastRequest, "no request")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path), "no queue entry")

        defaults.set([PinTestPKI.leafPin], forKey: "espresso.pins")
        await NSEReceivedReporter.report(
            notificationId: 8123, appGroupId: group, session: URLSession(configuration: cfg),
            pushToken: { _ in "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90" },
            deviceId: { _ in "device-1" }, queueFile: queueFile, signer: { _, _ in nil })
        XCTAssertNotNil(StubURLProtocol.lastRequest, "with a pin it goes")
    }


    func testPC6_plainHttpIsRefusedOutsideADebugBuild() throws {
        let https = URL(string: "https://api.espressonotify.com")!
        let http = URL(string: "http://localhost:8080")!
        for debug in [true, false] { XCTAssertNoThrow(try TransportPolicy.validate(baseURL: https, isDebugBuild: debug)) }
        XCTAssertNoThrow(try TransportPolicy.validate(baseURL: URL(string: "HTTPS://API.EXAMPLE.COM")!, isDebugBuild: false))
        XCTAssertNoThrow(try TransportPolicy.validate(baseURL: http, isDebugBuild: true), "a local server in a debug build")
        XCTAssertThrowsError(try TransportPolicy.validate(baseURL: http, isDebugBuild: false)) { error in
            guard case EspressoNotifyError.invalidArgument(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("https"))
        }
        XCTAssertThrowsError(try TransportPolicy.validate(baseURL: URL(string: "HTTP://EXAMPLE.COM")!, isDebugBuild: false))
        for odd in ["ftp://example.com", "file:///etc/hosts", "example.com"] {
            for debug in [true, false] {
                XCTAssertThrowsError(try TransportPolicy.validate(baseURL: URL(string: odd)!, isDebugBuild: debug), "\(odd)")
            }
        }
    }

    func testPC6b_initializeAppliesThePolicyAndLeavesNothingBehind() throws {
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil }
        XCTAssertThrowsError(try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_abc123", baseURL: URL(string: "ftp://api.example.com")!),
            keychainBackend: InMemoryKeychainBackend()))
        XCTAssertFalse(EspressoNotify.isInitialized, "a refused initialize leaves the SDK uninitialized")

        // This test build is a debug build: http is accepted (the release rule is stricter).
        XCTAssertTrue(TransportPolicy.isDebugBuild)
        XCTAssertNoThrow(try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_abc123", baseURL: URL(string: "http://localhost:9")!),
            keychainBackend: InMemoryKeychainBackend()))
    }
}

// feature: security.require-pinning
