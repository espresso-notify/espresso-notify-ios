// A non-2xx answer becomes a typed error carrying the HTTP status, the
// body `code`, the `Retry-After` seconds and the request path.
//
// Every wire shape here is read from the contract fixtures (Fixtures/contract/error_*.json),
// generated from the backend. The React Native SDK is the behavior reference
// (readErrorCode, parseRetryAfter, redactPath).

import XCTest
@testable import EspressoNotify

final class TypedHTTPErrorTests: XCTestCase {

    override func setUp() {
        super.setUp()
        resetStub()
    }

    override func tearDown() {
        resetStub()
        super.tearDown()
    }

    private func resetStub() {
        StubURLProtocol.stubbedStatusCode = 200
        StubURLProtocol.stubbedData = Data()
        StubURLProtocol.stubbedHeaders = [:]
        StubURLProtocol.lastRequest = nil
        StubURLProtocol.stubbedError = nil
    }

    private struct Thrown {
        let status: Int
        let code: String?
        let retryAfter: Int?
        let path: String
        let description: String
    }

    private func thrownBySend(path: String = "/v1/devices/identify") async throws -> Thrown {
        let transport = try EspressoTransport.stubbed()
        do {
            _ = try await transport.send(EspressoRequest(method: "POST", path: path), op: "identify")
        } catch let error as EspressoNotifyError {
            return try unpack(error)
        }
        throw XCTSkip("send did not throw")  // unreachable: every caller serves a non-2xx answer
    }

    private func unpack(_ error: EspressoNotifyError) throws -> Thrown {
        // The two signing refusals have their own cases; they still carry the status and the code.
        switch error {
        case .signatureDeviceMismatch(let path):
            return Thrown(status: 403, code: error.serverCode, retryAfter: nil, path: path,
                          description: error.errorDescription ?? "")
        case .unknownSigningKey(let path):
            return Thrown(status: 401, code: error.serverCode, retryAfter: nil, path: path,
                          description: error.errorDescription ?? "")
        default: break
        }
        guard case .http(let status, let code, let retryAfter, let path) = error else {
            XCTFail("expected EspressoNotifyError.http, got \(error)")
            throw error
        }
        return Thrown(status: status, code: code, retryAfter: retryAfter, path: path,
                      description: error.errorDescription ?? "")
    }

    // MARK: - Every error fixture decodes

    /// The status, code and Retry-After seconds expected for each generated fixture.
    private static let expected: [String: (status: Int, code: String?, retryAfter: Int?)] = [
        "error_400_identity_hash_unsupported.json": (400, "identity_hash_unsupported", nil),
        "error_400_invalid_sdk.json": (400, "invalid_sdk", nil),
        "error_401_identity_token_expired.json": (401, "identity_token_expired", nil),
        "error_503_identity_verification_unavailable.json": (503, "identity_verification_unavailable", nil),
        "error_401_attestation.json": (401, "attestation_required", nil),
        "error_401_attestation_failed.json": (401, "attestation_failed", nil),
        "error_403_device_mismatch.json": (403, "device_mismatch", nil),
        "error_403_identity.json": (403, "identity_verification_failed", nil),
        "error_403_signature_device_mismatch.json": (403, "signature_device_mismatch", nil),
        "error_404_unknown_device.json": (404, "unknown_device", nil),
        "error_429_retry_after.json": (429, "rate_limited", 30),                   // Retry-After: 30
        "error_503_attestation_provider_unavailable.json": (503, "attestation_provider_unavailable", nil),
    ]

    func testEveryErrorFixtureBecomesATypedError() async throws {
        let names = try ContractFixtures.names(withPrefix: "error_")
        XCTAssertEqual(Set(names), Set(Self.expected.keys),
                       "a new or removed error fixture must get its expectation here")
        for name in names {
            let answer = try ContractFixtures.errorAnswer(name)
            ContractFixtures.serve(answer)
            let thrown = try await thrownBySend()
            let want = try XCTUnwrap(Self.expected[name], name)
            XCTAssertEqual(thrown.status, want.status, "\(name): status")
            XCTAssertEqual(thrown.code, want.code, "\(name): code")
            XCTAssertEqual(thrown.retryAfter, want.retryAfter, "\(name): retryAfter")
            XCTAssertEqual(thrown.path, "/v1/devices/identify", "\(name): path")
        }
    }

    func testCodeComesFromTheBodyCodeElseTheBodyError() throws {
        // A body with only `error` (the answer of a server that sends no `code`) still gives its `error` as the code.
        let onlyError = Data(#"{"error":"attestation_required"}"#.utf8)
        XCTAssertEqual(EspressoTransport.errorCode(inBody: onlyError), "attestation_required")
        // The answers of the server carry the `code` and a message in the language of the request.
        let both = try ContractFixtures.errorAnswer("error_403_identity.json")
        XCTAssertEqual(EspressoTransport.errorCode(inBody: both.body), "identity_verification_failed")
    }

    func testSendDecodableRaisesTheSameTypedError() async throws {
        ContractFixtures.serve(try ContractFixtures.errorAnswer("error_429_retry_after.json"))
        let transport = try EspressoTransport.stubbed()
        struct Reply: Decodable {}
        do {
            let _: Reply = try await transport.sendDecodable(
                EspressoRequest(method: "GET", path: "/v1/notifications/categories"), op: "categories")
            XCTFail("a 429 must throw")
        } catch let error as EspressoNotifyError {
            let thrown = try unpack(error)
            XCTAssertEqual(thrown.status, 429)
            XCTAssertEqual(thrown.code, "rate_limited")
            XCTAssertEqual(thrown.retryAfter, 30)
            XCTAssertEqual(thrown.path, "/v1/notifications/categories")
        }
    }

    // MARK: - Message never carries the body

    func testMessageNamesStatusAndPathButNeverTheBody() async throws {
        let answer = try ContractFixtures.errorAnswer("error_403_identity.json")
        ContractFixtures.serve(answer)
        let thrown = try await thrownBySend()
        XCTAssertEqual(thrown.description,
                       "[espresso-notify] request failed: HTTP 403: Forbidden — /v1/devices/identify")
        XCTAssertFalse(thrown.description.contains("identity_verification_failed"),
                       "the response body must not reach the message")
    }

    // MARK: - Body without a usable code

    func testEmptyAndNonJSONBodiesGiveNoCode() async throws {
        StubURLProtocol.stubbedStatusCode = 502
        StubURLProtocol.stubbedData = Data()
        var thrown = try await thrownBySend()
        XCTAssertEqual(thrown.status, 502)
        XCTAssertNil(thrown.code)

        StubURLProtocol.stubbedData = Data("<html>upstream-secret-marker</html>".utf8)
        thrown = try await thrownBySend()
        XCTAssertNil(thrown.code, "a body that is not JSON has no code")
        XCTAssertFalse(thrown.description.contains("upstream-secret-marker"))
    }

    // MARK: - Path redaction

    func testPathLosesItsQueryStringAndFragment() async throws {
        ContractFixtures.serve(try ContractFixtures.errorAnswer("error_404_unknown_device.json"))
        var thrown = try await thrownBySend(path: "/v1/devices/lifecycle?device_id=abc-123")
        XCTAssertEqual(thrown.path, "/v1/devices/lifecycle")
        thrown = try await thrownBySend(path: "/v1/devices/lifecycle#frag")
        XCTAssertEqual(thrown.path, "/v1/devices/lifecycle")
    }

    // MARK: - Retry-After parsing: seconds or HTTP date

    func testRetryAfterAsSeconds() {
        XCTAssertEqual(EspressoTransport.parseRetryAfter("30"), 30)
        XCTAssertEqual(EspressoTransport.parseRetryAfter(" 7 "), 7)
        XCTAssertEqual(EspressoTransport.parseRetryAfter("0"), 0)
    }

    func testRetryAfterAsHTTPDateIsTheSecondsUntilIt() {
        let now = Date(timeIntervalSince1970: 1_792_567_620)   // Wed, 21 Oct 2026 07:27:00 GMT
        XCTAssertEqual(EspressoTransport.parseRetryAfter("Wed, 21 Oct 2026 07:28:00 GMT", now: now), 60)
        XCTAssertEqual(EspressoTransport.parseRetryAfter("Wed, 21 Oct 2026 07:00:00 GMT", now: now), 0,
                       "a date in the past is zero seconds, never negative")
    }

    func testRetryAfterThatIsNeitherIsNil() {
        for raw in [nil, "", "soon", "-5", "1e3", "1234567890"] as [String?] {
            XCTAssertNil(EspressoTransport.parseRetryAfter(raw), "\(String(describing: raw)) is not a usable Retry-After")
        }
    }

    func testHTTPDateHeaderReachesTheError() async throws {
        let future = Date().addingTimeInterval(120)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        var answer = try ContractFixtures.errorAnswer("error_429_retry_after.json")
        answer = ContractFixtures.ErrorAnswer(name: answer.name, status: answer.status, body: answer.body,
                                              bodyObject: answer.bodyObject,
                                              headers: ["Retry-After": formatter.string(from: future)])
        ContractFixtures.serve(answer)
        let thrown = try await thrownBySend()
        let seconds = try XCTUnwrap(thrown.retryAfter)
        XCTAssertTrue((115...121).contains(seconds), "expected about 120 seconds, got \(seconds)")
    }
}

// feature: queue.typed-http-error
