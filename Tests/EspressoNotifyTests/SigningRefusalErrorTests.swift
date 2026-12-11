// 403 `signature_device_mismatch` and 401 `unknown_signing_key`
// are typed cases of `EspressoNotifyError` that carry the server code.
//
// The real transport answers from a URL stub; the wire shapes are the contract fixture
// error_403_signature_device_mismatch.json and bodies built the same way ({"code", "error"}).
//
//   - each code maps to its typed case on a plain call, on a call that decodes an answer and on a signed call
//   - the register throws them, and the retry policy does not try again (one request, no wait)
//   - another 403 or 401 code, and these codes under another status, keep the generic `.http` case
//   - one fixed-code warning per answer: no path, no id, no token
//   - the queue drops an event refused this way, like any other refusal for good
//   - the erase attempt of `wipeLocalData` counts them as not confirmed
//   - the message names the code and the path, never the body
//
// feature: queue.typed-http-error
// feature: security.request-signing

import XCTest
@testable import EspressoNotify

/// Forwards to the real transport and counts what it sent.
private final class CountingTransport: EspressoTransporting, @unchecked Sendable {
    private let base: EspressoTransport
    private let lock = NSLock()
    private var paths: [String] = []

    init(_ base: EspressoTransport) { self.base = base }

    var sentPaths: [String] { lock.withLock { paths } }

    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        lock.withLock { paths.append(request.path) }
        return try await base.send(request, op: op)
    }

    func makeURLRequest(_ request: EspressoRequest) -> URLRequest { base.makeURLRequest(request) }
}

private actor Waits {
    private(set) var seconds: [TimeInterval] = []
    func add(_ value: TimeInterval) { seconds.append(value) }
}

final class SigningRefusalErrorTests: XCTestCase {

    private let mismatchFixture = "error_403_signature_device_mismatch.json"

    override func setUp() {
        super.setUp()
        reset()
    }

    override func tearDown() {
        reset()
        EspressoLog.sink = nil
        EspressoLog.level = .error
        super.tearDown()
    }

    private func reset() {
        StubURLProtocol.stubbedStatusCode = 200
        StubURLProtocol.stubbedData = Data()
        StubURLProtocol.stubbedHeaders = [:]
        StubURLProtocol.lastRequest = nil
        StubURLProtocol.stubbedError = nil
    }

    /// The answer of the server for a code, shaped like the fixture.
    private func serve(_ status: Int, code: String) {
        StubURLProtocol.stubbedStatusCode = status
        StubURLProtocol.stubbedData = Data(#"{"code":"\#(code)","error":"The signature does not belong to this device."}"#.utf8)
    }

    private func serveUnknownSigningKey() { serve(401, code: "unknown_signing_key") }

    private func thrown(path: String = "/v1/devices/register") async -> EspressoNotifyError? {
        do {
            let transport = try EspressoTransport.stubbed()
            _ = try await transport.send(EspressoRequest(method: "POST", path: path), op: "register")
        } catch let error as EspressoNotifyError {
            return error
        } catch {
            XCTFail("\(error)")
        }
        return nil
    }


    func testSR1a_theFixtureOf403SignatureDeviceMismatchIsItsTypedCase() async throws {
        ContractFixtures.serve(try ContractFixtures.errorAnswer(mismatchFixture))
        let error = await thrown()
        guard case .signatureDeviceMismatch(let path)? = error else { return XCTFail("got \(String(describing: error))") }
        XCTAssertEqual(path, "/v1/devices/register")
        XCTAssertEqual(error?.serverCode, "signature_device_mismatch")
    }

    func testSR1b_401UnknownSigningKeyIsItsTypedCase() async throws {
        serveUnknownSigningKey()
        let error = await thrown(path: "/v1/devices/identify?external_id=user-1")
        guard case .unknownSigningKey(let path)? = error else { return XCTFail("got \(String(describing: error))") }
        XCTAssertEqual(path, "/v1/devices/identify", "the query string never reaches the error")
        XCTAssertEqual(error?.serverCode, "unknown_signing_key")
    }

    func testSR1c_aCallThatDecodesAnAnswerThrowsThemToo() async throws {
        struct Reply: Decodable {}
        let transport = try EspressoTransport.stubbed()
        for (status, code) in [(403, "signature_device_mismatch"), (401, "unknown_signing_key")] {
            serve(status, code: code)
            do {
                let _: Reply = try await transport.sendDecodable(
                    EspressoRequest(method: "GET", path: "/v1/notifications/categories"), op: "categories")
                XCTFail("\(code) must throw")
            } catch let error as EspressoNotifyError {
                XCTAssertEqual(error.serverCode, code)
                if case .http = error { XCTFail("\(code) must not stay generic") }
            }
        }
    }

    func testSR1d_aSignedCallThrowsThem() async throws {
        let transport = try EspressoTransport.stubbed()
        transport.requestSigner = { urlRequest, _ in urlRequest.setValue("signed", forHTTPHeaderField: "X-KM-Signature") }
        for (status, code) in [(403, "signature_device_mismatch"), (401, "unknown_signing_key")] {
            serve(status, code: code)
            StubURLProtocol.lastRequest = nil
            do {
                _ = try await transport.send(EspressoRequest(method: "DELETE", path: "/v1/devices"), op: "erase")
                XCTFail("\(code) must throw")
            } catch let error as EspressoNotifyError {
                XCTAssertEqual(error.serverCode, code)
            }
            XCTAssertEqual(StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-KM-Signature"), "signed",
                           "the call was signed")
        }
    }


    private func devices(_ counting: CountingTransport, waits: Waits) throws -> EspressoNotifyDevices {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_signing_refusal_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = EspressoStore(transport: counting, container: dir)
        let info = DeviceInfo(deviceId: "device-1", appVersion: "1.0.0", osVersion: "17.0",
                              timezone: "America/Sao_Paulo", locale: "pt-BR")
        let retry = RetryPolicy(maxAttempts: 6, sleep: { await waits.add($0) }, random: { 0 })
        return EspressoNotifyDevices(transport: counting, store: store, deviceInfo: info, retry: retry)
    }

    func testSR2_theRegisterThrowsThemAndTheRetryPolicyDoesNotTryAgain() async throws {
        for (status, code) in [(403, "signature_device_mismatch"), (401, "unknown_signing_key")] {
            serve(status, code: code)
            let counting = CountingTransport(try EspressoTransport.stubbed())
            let waits = Waits()
            let devices = try devices(counting, waits: waits)
            do {
                _ = try await devices.register(token: "tok-1")
                XCTFail("\(code) must throw")
            } catch let error as EspressoNotifyError {
                XCTAssertEqual(error.serverCode, code)
                switch error {
                case .signatureDeviceMismatch, .unknownSigningKey: break
                default: XCTFail("\(code) must be a typed case, got \(error)")
                }
            }
            XCTAssertEqual(counting.sentPaths.filter { $0 == "/v1/devices/register" }.count, 1,
                           "\(code): one request, never a retry")
            let waited = await waits.seconds
            XCTAssertTrue(waited.isEmpty, "\(code): no wait")
        }
    }

    func testSR2b_theRetryPolicyNeverRetriesThem() {
        XCTAssertFalse(RetryPolicy.isRetryable(EspressoNotifyError.signatureDeviceMismatch(path: "/v1/devices/register")))
        XCTAssertFalse(RetryPolicy.isRetryable(EspressoNotifyError.unknownSigningKey(path: "/v1/devices/register")))
    }


    func testSR3_anotherCodeOrAnotherStatusKeepsTheGenericCase() async throws {
        let cases: [(Int, String)] = [
            (403, "device_mismatch"), (403, "identity_verification_failed"), (403, "invalid_signature"),
            (401, "identity_token_expired"), (401, "attestation_required"), (401, "signature_expired"),
            (401, "signature_device_mismatch"), (403, "unknown_signing_key"),
        ]
        for (status, code) in cases {
            serve(status, code: code)
            let error = await thrown()
            guard case .http(let gotStatus, let gotCode, _, _)? = error else { return XCTFail("\(status) \(code): \(String(describing: error))") }
            XCTAssertEqual(gotStatus, status)
            XCTAssertEqual(gotCode, code)
        }
        // The fixture of the generic device mismatch keeps its case, and an answer with no code does too.
        ContractFixtures.serve(try ContractFixtures.errorAnswer("error_403_device_mismatch.json"))
        guard case .http(403, "device_mismatch", _, _)? = await thrown() else { return XCTFail("device_mismatch fixture") }
        StubURLProtocol.stubbedStatusCode = 403
        StubURLProtocol.stubbedData = Data()
        guard case .http(403, nil, _, _)? = await thrown() else { return XCTFail("empty 403") }
        XCTAssertNil(EspressoNotifyError.notInitialized.serverCode)
    }


    func testSR4_oneFixedCodeWarningPerAnswerAndNothingElse() async throws {
        let lines = LockedValue<[(EspressoNotifyLogLevel, String)]>([])
        EspressoLog.level = .verbose
        EspressoLog.sink = { level, text in lines.withLock { $0.append((level, text)) } }

        ContractFixtures.serve(try ContractFixtures.errorAnswer(mismatchFixture))
        _ = await thrown(path: "/v1/devices/register?push_token=secret-token")
        var seen = lines.withLock { $0 }
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.0, .warn)
        XCTAssertEqual(seen.first?.1, EspressoTransport.signatureDeviceMismatchWarning)
        XCTAssertTrue(seen.first?.1.hasPrefix("signature_device_mismatch:") == true)

        lines.withLock { $0.removeAll() }
        serveUnknownSigningKey()
        _ = await thrown(path: "/v1/devices/register?push_token=secret-token")
        seen = lines.withLock { $0 }
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.0, .warn)
        XCTAssertEqual(seen.first?.1, EspressoTransport.unknownSigningKeyWarning)
        XCTAssertTrue(seen.first?.1.hasPrefix("unknown_signing_key:") == true)

        for (_, text) in seen {
            XCTAssertFalse(text.contains("secret-token"))
            XCTAssertFalse(text.contains("/v1/"))
        }

        // Another refusal logs nothing here.
        lines.withLock { $0.removeAll() }
        serve(403, code: "device_mismatch")
        _ = await thrown()
        XCTAssertTrue(lines.withLock { $0 }.isEmpty)
    }


    func testSR5_theQueueDropsAnEventRefusedThisWay() {
        let track = QueueClassifier.trackEndpoint
        XCTAssertEqual(QueueClassifier.classify(EspressoNotifyError.signatureDeviceMismatch(path: track), endpoint: track, attempt: 1),
                       .drop(status: 403, code: "signature_device_mismatch"))
        XCTAssertEqual(QueueClassifier.classify(EspressoNotifyError.unknownSigningKey(path: track), endpoint: track, attempt: 1),
                       .drop(status: 401, code: "unknown_signing_key"))
    }


    func testSR6_theEraseAttemptCountsThemAsNotConfirmed() async throws {
        XCTAssertFalse(DeviceErase.isConfirmed(EspressoNotifyError.signatureDeviceMismatch(path: "/v1/devices")))
        XCTAssertFalse(DeviceErase.isConfirmed(EspressoNotifyError.unknownSigningKey(path: "/v1/devices")))
        for (status, code) in [(403, "signature_device_mismatch"), (401, "unknown_signing_key")] {
            serve(status, code: code)
            let transport = try EspressoTransport.stubbed()
            let confirmed = await DeviceErase.send(transport: transport, deviceId: "device-1", identityToken: nil)
            XCTAssertFalse(confirmed, code)
        }
    }


    func testSR7_theMessageNamesTheCodeAndThePathButNeverTheBody() async throws {
        ContractFixtures.serve(try ContractFixtures.errorAnswer(mismatchFixture))
        let mismatchError = await thrown()
        let mismatch = try XCTUnwrap(mismatchError?.errorDescription)
        XCTAssertTrue(mismatch.hasPrefix("[espresso-notify]"))
        XCTAssertTrue(mismatch.contains("signature_device_mismatch"))
        XCTAssertTrue(mismatch.contains("/v1/devices/register"))
        XCTAssertTrue(mismatch.contains("dashboard") && mismatch.contains("secret key"), "it names the way out")
        XCTAssertFalse(mismatch.contains("does not belong to this device"), "never the body")

        serveUnknownSigningKey()
        let unknownError = await thrown()
        let unknown = try XCTUnwrap(unknownError?.errorDescription)
        XCTAssertTrue(unknown.contains("unknown_signing_key"))
        XCTAssertTrue(unknown.contains("/v1/devices/register"))
        XCTAssertFalse(unknown.contains("does not belong to this device"))
    }
}
