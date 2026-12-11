// EspressoTransport XCTest suite using URLProtocol stub.
// TDD: these tests were written BEFORE the implementation to drive the transport design.
//
// Coverage:
//   - projectId validation (sk_ throws, non-pk_ warns but doesn't throw, empty throws)
//   - Secret key rejected at init time (validated() is called in the designated init)
//   - Bearer auth header set on every request (never X-Project-Token)
//   - Content-Type: application/json set when body is present
//   - HTTP 2xx / 204 → success (returns status code)
//   - HTTP non-2xx → throws EspressoNotifyError.http(status:code:retryAfter:path:)
//   - Error message format: "[espresso-notify] <op> failed: HTTP <status>: <statusText> — <path>"
//   - Network/URLSession errors wrapped and rethrown as EspressoNotifyError.transport
//   - queryItems sorted lexicographically
//   - configurable baseURL via init param
//   - X-Project-Token header is NEVER sent

import XCTest
@testable import EspressoNotify

// MARK: - Stub URLProtocol

/// Minimal URLProtocol stub that returns a pre-configured (statusCode, data) pair
/// for any request.  Registered/unregistered per test via setUp/tearDown.
final class StubURLProtocol: URLProtocol {
    // Per-class (not per-instance) state — set before each test case.
    nonisolated(unsafe) static var stubbedStatusCode: Int = 200
    nonisolated(unsafe) static var stubbedData: Data = Data()
    /// Response headers (for example `Retry-After`) sent with the stubbed answer.
    nonisolated(unsafe) static var stubbedHeaders: [String: String] = [:]
    nonisolated(unsafe) static var lastRequest: URLRequest?
    /// When non-nil, the stub calls `client?.urlProtocol(_:didFailWithError:)` instead of a normal response.
    nonisolated(unsafe) static var stubbedError: Error?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        StubURLProtocol.lastRequest = request

        if let error = StubURLProtocol.stubbedError {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }

        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: StubURLProtocol.stubbedStatusCode,
            httpVersion: nil,
            headerFields: StubURLProtocol.stubbedHeaders
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: StubURLProtocol.stubbedData)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Helper to build a stubbed transport

extension EspressoTransport {
    /// Creates a transport whose URLSession uses `StubURLProtocol` so no real
    /// network calls are made.  Throws if projectId is invalid.
    static func stubbed(
        projectId: String = "pk_test_abc123",
        baseURL: URL = URL(string: "https://api.espressonotify.com")!
    ) throws -> EspressoTransport {
        let cfg = EspressoConfig(projectId: projectId, baseURL: baseURL)
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [StubURLProtocol.self]
        return try EspressoTransport(config: cfg, sessionConfiguration: sessionCfg)
    }
}

// MARK: - Test Suite

final class EspressoTransportTests: XCTestCase {

    override func setUp() {
        super.setUp()
        StubURLProtocol.stubbedStatusCode = 200
        StubURLProtocol.stubbedData = Data()
        StubURLProtocol.stubbedHeaders = [:]
        StubURLProtocol.lastRequest = nil
        StubURLProtocol.stubbedError = nil
    }

    // MARK: projectId validation (static)

    func testSkPrefixThrows() {
        XCTAssertThrowsError(
            try EspressoTransport.validated(projectId: "sk_live_secret123")
        ) { error in
            guard case EspressoNotifyError.invalidProjectId(let msg) = error else {
                return XCTFail("Expected EspressoNotifyError.invalidProjectId, got \(error)")
            }
            XCTAssertTrue(msg.contains("sk_"), "Error message should mention sk_")
            XCTAssertTrue(msg.contains("[espresso-notify]"))
        }
    }

    func testSecretWordWithoutSkPrefixWarnsButDoesNotThrow() {
        // The rule is the secret-key prefix and format, not a loose `secret` substring.
        XCTAssertNoThrow(try EspressoTransport.validated(projectId: "secret_live_abc"))
    }

    func testEmptyProjectIdThrows() {
        XCTAssertThrowsError(
            try EspressoTransport.validated(projectId: "")
        ) { error in
            guard case EspressoNotifyError.invalidProjectId = error else {
                return XCTFail("Expected EspressoNotifyError.invalidProjectId, got \(error)")
            }
        }
    }

    func testNonPkPrefixDoesNotThrow() {
        // warn only — must NOT throw
        XCTAssertNoThrow(try EspressoTransport.validated(projectId: "live_token_xyz"))
    }

    func testPkPrefixDoesNotThrow() {
        XCTAssertNoThrow(try EspressoTransport.validated(projectId: "pk_live_abc123"))
    }

    // MARK: projectId validation at init time
    // These tests verify that the security gate is enforced at construction time,
    // not just via the static validated() function in isolation.

    /// Init with sk_ key must throw — the caller can never bypass the guard.
    func testInitWithSecretKeyThrows() {
        let cfg = EspressoConfig(projectId: "sk_live_secret_shouldnotwork")
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [StubURLProtocol.self]
        XCTAssertThrowsError(
            try EspressoTransport(config: cfg, sessionConfiguration: sessionCfg)
        ) { error in
            guard case EspressoNotifyError.invalidProjectId(let msg) = error else {
                return XCTFail("Expected EspressoNotifyError.invalidProjectId at init time, got \(error)")
            }
            XCTAssertTrue(msg.contains("sk_"),
                          "Error message must mention sk_; got: \(msg)")
            XCTAssertTrue(msg.contains("[espresso-notify]"),
                          "Error message must carry the SDK prefix; got: \(msg)")
        }
    }

    /// Verify convenience init also rejects secret keys (not just the designated init).
    func testConvenienceInitWithSecretKeyThrows() {
        let cfg = EspressoConfig(projectId: "sk_live_secret")
        XCTAssertThrowsError(
            try EspressoTransport(config: cfg)
        ) { error in
            guard case EspressoNotifyError.invalidProjectId = error else {
                return XCTFail("Expected EspressoNotifyError.invalidProjectId from convenience init, got \(error)")
            }
        }
    }

    /// Verify init with a valid pk_ key does NOT throw.
    func testInitWithValidPublicKeyDoesNotThrow() throws {
        let cfg = EspressoConfig(projectId: "pk_live_valid123")
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [StubURLProtocol.self]
        // Must not throw
        _ = try EspressoTransport(config: cfg, sessionConfiguration: sessionCfg)
    }

    // MARK: Authorization header

    func testBearerHeaderSet() async throws {
        let transport = try EspressoTransport.stubbed(projectId: "pk_live_test")
        let req = EspressoRequest(method: "POST", path: "/v1/devices/register", body: Data("{}".utf8))
        _ = try await transport.send(req, op: "register")

        let authHeader = StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization")
        XCTAssertEqual(authHeader, "Bearer pk_live_test")
    }

    func testXProjectTokenHeaderNeverSent() async throws {
        let transport = try EspressoTransport.stubbed(projectId: "pk_live_test")
        let req = EspressoRequest(method: "GET", path: "/v1/notifications/categories")
        _ = try await transport.send(req, op: "categories")

        let xProjectToken = StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Project-Token")
        XCTAssertNil(xProjectToken, "X-Project-Token must NEVER be sent (canonical is Bearer)")
    }

    // MARK: Content-Type header

    func testContentTypeSetWhenBodyPresent() async throws {
        let transport = try EspressoTransport.stubbed()
        let body = Data(#"{"pushToken":"abc"}"#.utf8)
        let req = EspressoRequest(method: "POST", path: "/v1/devices/register", body: body)
        _ = try await transport.send(req, op: "register")

        let ct = StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "Content-Type")
        XCTAssertEqual(ct, "application/json")
    }

    func testContentTypeAbsentWhenNoBody() async throws {
        let transport = try EspressoTransport.stubbed()
        let req = EspressoRequest(method: "GET", path: "/v1/notifications/categories")
        _ = try await transport.send(req, op: "categories")

        let ct = StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "Content-Type")
        XCTAssertNil(ct, "Content-Type should be absent when there is no request body")
    }

    // MARK: HTTP status handling

    func testHTTP200Succeeds() async throws {
        StubURLProtocol.stubbedStatusCode = 200
        let transport = try EspressoTransport.stubbed()
        let status = try await transport.send(
            EspressoRequest(method: "GET", path: "/v1/notifications/categories"),
            op: "categories"
        )
        XCTAssertEqual(status, 200)
    }

    func testHTTP204Succeeds() async throws {
        StubURLProtocol.stubbedStatusCode = 204
        let transport = try EspressoTransport.stubbed()
        let status = try await transport.send(
            EspressoRequest(method: "POST", path: "/v1/notifications/track"),
            op: "track"
        )
        XCTAssertEqual(status, 204)
    }

    func testHTTP400Throws() async throws {
        StubURLProtocol.stubbedStatusCode = 400
        let transport = try EspressoTransport.stubbed()

        do {
            _ = try await transport.send(
                EspressoRequest(method: "POST", path: "/v1/devices/register"),
                op: "register"
            )
            XCTFail("Expected throw on HTTP 400")
        } catch EspressoNotifyError.http(let status, _, _, let path) {
            XCTAssertEqual(status, 400)
            XCTAssertEqual(path, "/v1/devices/register")
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }

    func testHTTP401Throws() async throws {
        StubURLProtocol.stubbedStatusCode = 401
        let transport = try EspressoTransport.stubbed()

        do {
            _ = try await transport.send(
                EspressoRequest(method: "POST", path: "/v1/devices/identify"),
                op: "identify"
            )
            XCTFail("Expected throw on HTTP 401")
        } catch EspressoNotifyError.http(let status, _, _, let path) {
            XCTAssertEqual(status, 401)
            XCTAssertEqual(path, "/v1/devices/identify")
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }

    func testHTTP404Throws() async throws {
        StubURLProtocol.stubbedStatusCode = 404
        let transport = try EspressoTransport.stubbed()

        do {
            _ = try await transport.send(
                EspressoRequest(method: "POST", path: "/v1/devices/unregister"),
                op: "unregister"
            )
            XCTFail("Expected throw on HTTP 404")
        } catch EspressoNotifyError.http(let status, _, _, _) {
            XCTAssertEqual(status, 404)
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }

    func testHTTP500Throws() async throws {
        StubURLProtocol.stubbedStatusCode = 500
        let transport = try EspressoTransport.stubbed()

        do {
            _ = try await transport.send(
                EspressoRequest(method: "POST", path: "/v1/devices/register"),
                op: "register"
            )
            XCTFail("Expected throw on HTTP 500")
        } catch EspressoNotifyError.http(let status, _, _, _) {
            XCTAssertEqual(status, 500)
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }

    // MARK: Error message format
    // Contract: "[espresso-notify] <op> failed: HTTP <status>: <statusText> — <path>"
    // Example:  "[espresso-notify] register failed: HTTP 401: Unauthorized — /v1/devices/register"

    func testErrorMessageFormat() async throws {
        StubURLProtocol.stubbedStatusCode = 401
        let transport = try EspressoTransport.stubbed()

        do {
            _ = try await transport.send(
                EspressoRequest(method: "POST", path: "/v1/devices/register"),
                op: "register"
            )
            XCTFail("Expected throw")
        } catch let thrownError as EspressoNotifyError {
            // Use .localizedDescription on the ORIGINALLY-THROWN error — not a reconstruction.
            let msg = thrownError.localizedDescription
            // All required components must be present:
            // "[espresso-notify] <op> failed: HTTP <status>: <statusText> — <path>"
            XCTAssertTrue(msg.contains("[espresso-notify]"),
                          "Must contain '[espresso-notify]' prefix; got: \(msg)")
            XCTAssertTrue(msg.contains("register"),
                          "Must contain the operation name; got: \(msg)")
            XCTAssertTrue(msg.contains("401"),
                          "Must contain the HTTP status code; got: \(msg)")
            // Literal: "failed: HTTP"
            XCTAssertTrue(msg.contains("failed: HTTP"),
                          "Must contain 'failed: HTTP'; got: \(msg)")
            XCTAssertTrue(msg.contains("/v1/devices/register"),
                          "Must contain the request path; got: \(msg)")
            // Verify the exact format separator " — " is present between statusText and path
            XCTAssertTrue(msg.contains(" — "),
                          "Must contain ' — ' separator between statusText and path; got: \(msg)")
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }

    // MARK: Network error wrapping
    // URLErrors (timeout, SSL, no network) must be wrapped as EspressoNotifyError.transport,
    // not propagate as raw URLError. This ensures callers only need to catch EspressoNotifyError.

    func testNetworkErrorWrappedAsTransportError() async throws {
        // Simulate a URLError (e.g. network connection lost)
        let networkError = URLError(.networkConnectionLost)
        StubURLProtocol.stubbedError = networkError

        let transport = try EspressoTransport.stubbed()
        do {
            _ = try await transport.send(
                EspressoRequest(method: "POST", path: "/v1/devices/register"),
                op: "register"
            )
            XCTFail("Expected EspressoNotifyError.transport to be thrown on network failure")
        } catch EspressoNotifyError.transport(let underlying) {
            // The underlying error should be the URLError we injected
            let urlError = underlying as? URLError
            XCTAssertEqual(urlError?.code, .networkConnectionLost,
                           "Underlying error must preserve the original URLError code")
        } catch {
            XCTFail("Expected EspressoNotifyError.transport, got \(type(of: error)): \(error)")
        }
    }

    func testTimeoutErrorWrappedAsTransportError() async throws {
        let timeoutError = URLError(.timedOut)
        StubURLProtocol.stubbedError = timeoutError

        let transport = try EspressoTransport.stubbed()
        do {
            _ = try await transport.send(
                EspressoRequest(method: "POST", path: "/v1/devices/identify"),
                op: "identify"
            )
            XCTFail("Expected EspressoNotifyError.transport to be thrown on timeout")
        } catch EspressoNotifyError.transport {
            // pass — correct error type
        } catch {
            XCTFail("Expected EspressoNotifyError.transport, got \(type(of: error)): \(error)")
        }
    }

    // MARK: URL construction

    func testBaseURLUsed() async throws {
        let baseURL = URL(string: "https://staging.espressonotify.com")!
        let transport = try EspressoTransport.stubbed(baseURL: baseURL)
        let req = EspressoRequest(method: "GET", path: "/v1/notifications/categories")
        _ = try await transport.send(req, op: "categories")

        let requestURL = StubURLProtocol.lastRequest?.url?.absoluteString ?? ""
        XCTAssertTrue(requestURL.hasPrefix("https://staging.espressonotify.com"),
                      "Should use configured baseURL, got: \(requestURL)")
    }

    func testQueryItemsSortedLexicographically() async throws {
        let transport = try EspressoTransport.stubbed()
        var req = EspressoRequest(method: "GET", path: "/v1/notifications/categories")
        req.query = ["z_param": "last", "a_param": "first", "m_param": "middle"]
        _ = try await transport.send(req, op: "categories")

        let url = StubURLProtocol.lastRequest?.url?.absoluteString ?? ""
        // Extract query string portion
        guard let queryStart = url.firstIndex(of: "?") else {
            return XCTFail("No query string in URL: \(url)")
        }
        let queryString = String(url[url.index(after: queryStart)...])
        // Find positions of our params
        let aPos = queryString.range(of: "a_param")?.lowerBound
        let mPos = queryString.range(of: "m_param")?.lowerBound
        let zPos = queryString.range(of: "z_param")?.lowerBound
        XCTAssertNotNil(aPos); XCTAssertNotNil(mPos); XCTAssertNotNil(zPos)
        if let a = aPos, let m = mPos, let z = zPos {
            XCTAssertLessThan(a, m, "a_param must come before m_param")
            XCTAssertLessThan(m, z, "m_param must come before z_param")
        }
    }

    // MARK: HTTP method forwarding

    func testPUTMethodForwarded() async throws {
        let transport = try EspressoTransport.stubbed()
        let req = EspressoRequest(method: "PUT", path: "/v1/devices/metadata",
                                  body: Data(#"{"push_token":"abc","metadata":{}}"#.utf8))
        _ = try await transport.send(req, op: "metadata")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "PUT")
    }

    func testDELETEMethodForwarded() async throws {
        let transport = try EspressoTransport.stubbed()
        StubURLProtocol.stubbedStatusCode = 204
        let req = EspressoRequest(method: "DELETE", path: "/v1/devices",
                                  body: Data(#"{"push_token":"abc"}"#.utf8))
        _ = try await transport.send(req, op: "forgetDevice")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "DELETE")
    }

    // MARK: makeURLRequest (signing seam)

    func testMakeURLRequestReturnsCorrectURL() throws {
        let cfg = EspressoConfig(
            projectId: "pk_test_seam",
            baseURL: URL(string: "https://api.espressonotify.com")!
        )
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [StubURLProtocol.self]
        let transport = try EspressoTransport(config: cfg, sessionConfiguration: sessionCfg)
        let req = EspressoRequest(method: "POST", path: "/v1/devices/register",
                                  body: Data("{}".utf8))
        let urlReq = transport.makeURLRequest(req)
        XCTAssertEqual(urlReq.url?.path, "/v1/devices/register")
        XCTAssertEqual(urlReq.value(forHTTPHeaderField: "Authorization"), "Bearer pk_test_seam")
    }
}

// feature: security.private-transport
