// Signing fails closed.
//
// While signing is on, a request that cannot be signed is NOT sent unsigned. The real
// SigningTransportWrapper runs over the real EspressoTransport and a recording URL stub, with a signer
// that throws. Nothing may reach the network; the queue keeps its events; a direct call fails with the
// typed error; the attestation routes, exempt by design, and a register that cannot be signed still go
// unsigned.
//
//   - a direct call on a signed route (identify, metadata, unregister, erase) throws
//     `signingUnavailable` and sends nothing, through `send` and through `sendDecodable`
//   - /v1/attest/* (exempt) and a register the signer cannot sign are sent without X-KM-* headers
//   - a queued event stays queued after `flush()` and no request leaves; when the signer comes back
//     the same event goes, signed
//   - the queue classifies `signingUnavailable` as retryable, not as a refusal
//
// feature: security.request-signing

import XCTest
@testable import EspressoNotify

/// A signer that fails until `recover()`; the exempt route answers `nil`, like the real one.
private final class FlakySigner: RequestSigning, @unchecked Sendable {
    private let lock = NSLock()
    private var failing = true
    func recover() { lock.withLock { failing = false } }

    func signHeaders(method: String, path: String, query: [String: String], body: Data?)
        throws -> (ts: Int64, nonce: String, sig: String, deviceId: String)? {
        if path.hasPrefix("/v1/attest/") { return nil }
        if lock.withLock({ failing }) { throw SigningError.signingFailed("the key is not available") }
        return (1_700_000_000, "nonce-1", "c2ln", "device-1")
    }
}

final class SigningFailClosedTests: XCTestCase {

    override func setUp() {
        super.setUp()
        WireStub.reset()
    }

    override func tearDown() {
        WireStub.reset()
        super.tearDown()
    }

    private struct Answer: Decodable {}

    private func makeSignedTransport(_ signer: any RequestSigning) throws -> EspressoTransport {
        let transport = try EspressoTransport(config: EspressoConfig(projectId: "pk_test_signing"),
                                              sessionConfiguration: WireStub.sessionConfiguration)
        _ = SigningTransportWrapper(base: transport, signer: signer)
        return transport
    }

    private func makeStore(_ transport: any EspressoTransporting) throws -> EspressoStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_signing_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return EspressoStore(transport: transport, container: dir)
    }

    private func assertSigningUnavailable(_ error: Error, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        guard case EspressoNotifyError.signingUnavailable = error else {
            return XCTFail("expected signingUnavailable, got \(error) \(message)", file: file, line: line)
        }
    }


    func testSF1_aDirectCallOnASignedRouteThrowsTheTypedErrorAndSendsNothing() async throws {
        let transport = try makeSignedTransport(FlakySigner())
        let routes = [("POST", "/v1/devices/identify"), ("PUT", "/v1/devices/metadata"),
                      ("POST", "/v1/devices/unregister"), ("DELETE", "/v1/devices")]
        for (method, path) in routes {
            let request = EspressoRequest(method: method, path: path, body: Data("{}".utf8))
            do {
                _ = try await transport.send(request, op: "direct")
                XCTFail("\(path) must throw")
            } catch { assertSigningUnavailable(error, path) }
            do {
                let _: Answer = try await transport.sendDecodable(request, op: "direct")
                XCTFail("\(path) must throw")
            } catch { assertSigningUnavailable(error, path) }
        }
        XCTAssertEqual(WireStub.allHits.count, 0, "no request reached the network")
    }

    func testSF1b_identifyAndUpdateMetadataFailWithTheTypedErrorAndKeepTheLocalData() async throws {
        let transport = try makeSignedTransport(FlakySigner())
        let store = try makeStore(transport)
        await store.setLastToken("token-signing")
        let devices = EspressoNotifyDevices(
            transport: transport, store: store,
            deviceInfo: DeviceInfo(deviceId: "device-1", appVersion: "1.0", osVersion: "17.0", timezone: "UTC", locale: "en-US"))

        do {
            try await devices.identify(externalId: "user-1001")
            XCTFail("identify must throw")
        } catch { assertSigningUnavailable(error, "identify") }
        do {
            try await devices.updateMetadata(["plan": "pro"])
            XCTFail("updateMetadata must throw")
        } catch { assertSigningUnavailable(error, "updateMetadata") }

        XCTAssertEqual(WireStub.allHits.count, 0)
        let token = await store.lastToken
        XCTAssertEqual(token, "token-signing", "a failed call changes nothing on the device")
    }


    func testSF2_attestationAndARegisterThatCannotBeSignedGoUnsigned() async throws {
        let transport = try makeSignedTransport(FlakySigner())
        for path in ["/v1/devices/register", "/v1/attest/challenge"] {
            _ = try await transport.send(EspressoRequest(method: "POST", path: path, body: Data("{}".utf8)), op: "exempt")
        }

        XCTAssertEqual(WireStub.allHits.map(\.path), ["/v1/devices/register", "/v1/attest/challenge"])
        for hit in WireStub.allHits {
            XCTAssertNil(hit.headers["X-KM-Signature"], "\(hit.path) carries no signature")
            XCTAssertNil(hit.headers["X-KM-Device-Id"])
        }
    }


    func testSF3_aQueuedEventStaysQueuedAndGoesSignedWhenTheSignerComesBack() async throws {
        let signer = FlakySigner()
        let transport = try makeSignedTransport(signer)
        let store = try makeStore(transport)
        let body = try ContractFixtures.data("track_request.json")
        await store.enqueue(endpoint: "/v1/notifications/track", body: body, triggerFlush: false)
        let before = await store.queueCount

        await store.flush(.force)

        let after = await store.queueCount
        XCTAssertEqual(before, 1)
        XCTAssertEqual(after, before, "the queue length did not drop")
        XCTAssertEqual(WireStub.allHits.count, 0, "no unsigned request left")

        signer.recover()
        await store.flush(.force)

        let sent = WireStub.hits(to: "/v1/notifications/track")
        XCTAssertEqual(sent.count, 1, "the same event goes once the signer is back")
        XCTAssertEqual(sent.first?.headers["X-KM-Signature"], "c2ln", "and it goes signed")
        let drained = await store.queueCount
        XCTAssertEqual(drained, 0)
    }


    func testSF4_theQueueTreatsSigningUnavailableAsRetryableNotAsARefusal() {
        for endpoint in ["/v1/notifications/track", "/v1/devices/lifecycle", "/v1/devices/metadata"] {
            XCTAssertEqual(QueueClassifier.classify(EspressoNotifyError.signingUnavailable, endpoint: endpoint, attempt: 1),
                           .retry(retryAfter: nil, network: false, race: false), endpoint)
        }
    }
}
