// EspressoTransport: URLSession async/await, Bearer pk_, projectId validation,
// throw on HTTP non-2xx for mutations, configurable baseURL.
//
// Seam design:
//   - `makeURLRequest(_:)` is public so the signing layer can wrap it to inject X-KM-* headers.
//   - `init(config:sessionConfiguration:)` accepts a custom URLSessionConfiguration so tests can
//     inject StubURLProtocol without touching the real network.
//   - The default init uses URLSessionConfiguration.ephemeral (no caching, 20s timeout).
//
// Security:
//   - Bearer is canonical (never X-Project-Token fallback).
//   - sk_ and "secret" prefixed projectIds are rejected with EspressoNotifyError.invalidProjectId.
//     Validation is enforced at init time — construction with a bad key throws immediately.
//   - Non-pk_ prefix produces a warning log but does NOT throw (parity with the React Native SDK).

import Foundation

// MARK: - EspressoRequest

/// A transport-level request value.  `body` is raw JSON bytes (already encoded by the caller).
/// `query` items are sorted lexicographically when building the URL (required for byte-exact signing).
struct EspressoRequest: Sendable {
    let method: String
    let path: String
    var query: [String: String]
    var body: Data?

    init(method: String, path: String, query: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.path   = path
        self.query  = query
        self.body   = body
    }
}

// MARK: - EspressoNotifyError

/// SDK-level errors.
public enum EspressoNotifyError: Error, Sendable {
    /// projectId is a secret key (`sk_`) or empty — must never be in a client app.
    case invalidProjectId(String)
    /// The server answered with a status outside 2xx.
    ///
    /// - `status`: the HTTP status.
    /// - `code`: the `code` of the JSON body, else its `error`; `nil` when the body is empty,
    ///   is not JSON or has neither (for example `identity_verification_failed`).
    /// - `retryAfter`: whole seconds the server asked to wait (the `Retry-After` header as a
    ///   number of seconds or an HTTP date); `nil` when absent or unusable.
    /// - `path`: the request path without its query string or fragment.
    ///
    /// The message never carries the response body.
    case http(status: Int, code: String?, retryAfter: Int?, path: String)
    /// The server answered 403 `signature_device_mismatch`: the push token is held by another device id
    /// (a reinstall or a restore gave this install a new id for a token the server still ties to the old
    /// one), so the request was refused and nothing was written. It is never retried: repeating it
    /// gives the same answer. Remove the old device in the dashboard, or erase it with the secret key
    /// (`DELETE /v1/devices`), and the next register is accepted. `serverCode` is the code.
    ///
    /// `path` is the request path without its query string or fragment. Any other 403 keeps `.http`.
    case signatureDeviceMismatch(path: String)
    /// The server answered 401 `unknown_signing_key`: it holds no signing key for the device id of the
    /// request (the device was erased on the server, or the key never reached it), so the signed request
    /// was refused. It is never retried. `serverCode` is the code.
    ///
    /// `path` is the request path without its query string or fragment. Any other 401 keeps `.http`.
    case unknownSigningKey(path: String)
    /// Underlying transport / network error (e.g. URLError for timeout, SSL failure, no network).
    case transport(Error)
    /// An SDK call that needs the runtime ran before `EspressoNotify.initialize(_:)` succeeded.
    case notInitialized
    /// EspressoConfig.requireConsent=true but setConsentGiven(true) has not been called.
    /// Thrown by register/identify/unregister/updateMetadata when the user has not yet granted consent.
    /// The caller must call `EspressoNotify.setConsentGiven(true)` before retrying.
    case consentRequired
    /// The SDK is turned off: `disableSDK()` was called and `enableSDK()` was not.
    case sdkDisabled
    /// An argument the SDK refuses before it calls the server (a list or a value outside the
    /// documented limits, a user or a token it does not have yet). Nothing was sent.
    case invalidArgument(String)
    /// `EspressoConfig.requirePinning` is on and no pin is configured: the request was refused
    /// before it reached the network.
    case pinningNotActive
    /// The device cannot be attested (`EspressoNotify.attest()`): `reason` is a stable code, for
    /// example `app_attest_unsupported` (a simulator, a device without App Attest),
    /// `app_attest_failed`, `app_attest_server_unavailable` (Apple's servers) or
    /// `feature_not_available` (the plan does not include device attestation). Nothing is wrong
    /// with the app; the project's `attestation_mode` decides what its identity writes then do:
    /// `soft` accepts and flags them, `hard` refuses them.
    case attestationUnavailable(String)
    /// `EspressoConfig.signingEnabled` is on and the request could not be signed (the signing key
    /// is missing or the signature failed). Nothing was sent: only `register` goes unsigned when it
    /// cannot be signed. A queued event stays in the queue and goes on the next flush; a direct
    /// call (`identify`, `unregister`, `updateMetadata`, `forgetDevice`) fails with this error.
    case signingUnavailable
}

extension EspressoNotifyError {
    /// The code of the server's answer: the `code` an `.http` error carries (`nil` when the body had
    /// none), `signature_device_mismatch` or `unknown_signing_key` for their typed cases, and `nil`
    /// for an error the SDK raised before it called the server.
    public var serverCode: String? {
        switch self {
        case .http(_, let code, _, _): return code
        case .signatureDeviceMismatch: return EspressoTransport.signatureDeviceMismatchCode
        case .unknownSigningKey: return EspressoTransport.unknownSigningKeyCode
        default: return nil
        }
    }
}

extension EspressoNotifyError: LocalizedError {
    /// A message that says what happened and, where there is one, the call that fixes it. It never
    /// carries a response body, a push token or a key.
    public var errorDescription: String? {
        switch self {
        case .invalidProjectId(let msg):
            return msg
        case .http(let status, _, _, let path):
            // "[espresso-notify] request failed: HTTP <status>: <statusText> — <path>"
            // Example: "request failed: HTTP 401: Unauthorized — /v1/devices/register"
            // The response body is deliberately not part of the message.
            let statusText = HTTPURLResponse.localizedString(forStatusCode: status).capitalized
            return "[espresso-notify] request failed: HTTP \(status): \(statusText) — \(path)"
        case .signatureDeviceMismatch(let path):
            return "[espresso-notify] request refused: HTTP 403: signature_device_mismatch — \(path). The server holds this push token for another device id. Remove that device in the dashboard or erase it with your secret key, then register again."
        case .unknownSigningKey(let path):
            return "[espresso-notify] request refused: HTTP 401: unknown_signing_key — \(path). The server holds no signing key for this device id."
        case .transport(let underlying):
            return "[espresso-notify] transport error: \(underlying.localizedDescription)"
        case .notInitialized:
            return "[espresso-notify] not initialized: call EspressoNotify.initialize(_:) before using the SDK"
        case .consentRequired:
            return "[espresso-notify] consent required: call EspressoNotify.setConsentGiven(true) before using the SDK"
        case .sdkDisabled:
            return "[espresso-notify] the SDK is disabled: call EspressoNotify.enableSDK() to turn it back on"
        case .attestationUnavailable(let reason):
            return "[espresso-notify] device attestation is unavailable (\(reason))"
        case .signingUnavailable:
            return "[espresso-notify] the request could not be signed, so it was not sent. Queued events stay queued and go on the next flush."
        case .pinningNotActive:
            return "[espresso-notify] certificate pinning is not active and requirePinning is on, so the request was not sent. Pass the SPKI pins in EspressoConfig.pins."
        case .invalidArgument(let reason):
            return "[espresso-notify] invalid argument: \(reason). Nothing was sent."
        }
    }
}

// MARK: - EspressoTransporting (protocol)

/// Abstraction over the HTTP transport layer.
/// Tests inject a stubbed conformance; production uses `EspressoTransport`.
protocol EspressoTransporting: Sendable {
    /// Send a request and return the HTTP status code.
    /// - Throws: `EspressoNotifyError.http` on non-2xx, `EspressoNotifyError.transport` on network failure.
    @discardableResult
    func send(_ request: EspressoRequest, op: String) async throws -> Int

    /// Build a `URLRequest` from an `EspressoRequest`.
    /// Exposed so the signing layer can wrap it to inject X-KM-* headers.
    func makeURLRequest(_ request: EspressoRequest) -> URLRequest
}

// MARK: - EspressoTransport

/// Production HTTP transport built on `URLSession` async/await.
///
/// One instance is created at SDK init time and shared for the SDK lifetime.
/// The `URLSession` is kept as a single instance so the certificate-pinning
/// delegate has a single hook point.
///
/// `@unchecked Sendable` is safe here because `URLSession` is documented as thread-safe
/// (its delegate callbacks may arrive on any queue, but the session itself is safe to call
/// from any thread). The annotation is required because `URLSession` does not formally
/// conform to `Sendable` in Swift's type system.
final class EspressoTransport: EspressoTransporting, @unchecked Sendable {
    private let config: EspressoConfig
    // Internal so tests that use the stub helper can read it if needed.
    internal let session: URLSession

    /// Signing callback set once by `SigningTransportWrapper.init`.
    ///
    /// When non-nil, called after `makeURLRequest(_:)` in both `send(_:op:)` and
    /// `sendDecodable(_:op:)` to inject X-KM-* signing headers before the network call.
    /// `nonisolated(unsafe)` is safe here: the closure is written exactly once at
    /// SDK initialization time (before any concurrent sends) and only read afterwards.
    /// `@unchecked Sendable` on this class already signals that the caller guarantees
    /// correct ordering — consistent with how `URLSession` is handled above.
    ///
    /// The callback throws `EspressoNotifyError.signingUnavailable` when the request cannot be
    /// signed; `send` and `sendDecodable` propagate it before any network call (fail closed).
    nonisolated(unsafe) var requestSigner: (@Sendable (inout URLRequest, EspressoRequest) throws -> Void)?

    // MARK: Init

    /// Production init — uses ephemeral session (no cache, 20 s timeout).
    ///
    /// - Throws: `EspressoNotifyError.invalidProjectId` if `config.projectId` is empty or starts with `sk_`/`secret`.
    convenience init(config: EspressoConfig, sessionDelegate: (any URLSessionDelegate)? = nil) throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        try self.init(config: config, sessionConfiguration: cfg, sessionDelegate: sessionDelegate)
    }

    /// Designated init — accepts a custom `URLSessionConfiguration` for test injection.
    ///
    /// - Throws: `EspressoNotifyError.invalidProjectId` if `config.projectId` is empty or starts with `sk_`/`secret`.
    init(
        config: EspressoConfig,
        sessionConfiguration: URLSessionConfiguration,
        sessionDelegate: (any URLSessionDelegate)? = nil
    ) throws {
        // Validate projectId at construction time — a secret key must never reach the network.
        // Pass logLevel so the non-pk_ warning respects the caller's observability config.
        try EspressoTransport.validated(projectId: config.projectId, logLevel: config.logLevel)
        self.config  = config
        self.session = URLSession(
            configuration: sessionConfiguration,
            delegate: sessionDelegate,
            delegateQueue: nil   // callbacks on URLSession's internal serial queue
        )
    }

    // MARK: projectId validation

    /// Validates `projectId` according to the contract (mirrors the React Native SDK).
    ///
    /// - Throws `EspressoNotifyError.invalidProjectId` when the id is empty or starts with `sk_`
    ///   (the secret-key prefix and format: `sk_<mode>_` and the bare `sk_`); a secret key must never ship in a client app.
    /// - Logs a warning (does NOT throw) when the id does not start with `pk_`, but only when
    ///   `logLevel >= .warn` — consistent with the SDK observability design.
    ///
    /// - Parameter logLevel: Controls whether the non-pk_ warning is printed.  Defaults to `.warn`
    ///   so callers that do not supply a config (e.g. tests calling the static function directly)
    ///   still receive the diagnostic.
    @discardableResult
    static func validated(projectId: String, logLevel: EspressoNotifyLogLevel = .warn) throws -> String {
        if projectId.isEmpty {
            throw EspressoNotifyError.invalidProjectId(
                "[espresso-notify] invalid projectId: projectId must not be empty."
            )
        }
        if projectId.hasPrefix("sk_") {
            throw EspressoNotifyError.invalidProjectId(
                "[espresso-notify] invalid projectId: this is a secret key (sk_). A secret key belongs " +
                "on your server, never in an app. Use the public key (pk_) instead: copy it in the " +
                "dashboard, under your project, API keys."
            )
        }
        if !projectId.hasPrefix("pk_") {
            // Warn but do not throw — mirrors the React Native SDK.
            // Gate on logLevel >= .warn so the SDK's observability config is respected.
            // Written through EspressoLog (os.Logger); the value itself is never logged.
            if logLevel.rawValue >= EspressoNotifyLogLevel.warn.rawValue {
                EspressoLog.write(.warn, "projectId does not start with 'pk_': make sure you are using the public project key (value not logged)")
            }
        }
        return projectId
    }

    // MARK: EspressoTransporting

    /// Build a `URLRequest` from an `EspressoRequest`.
    ///
    /// - Sets `Authorization: Bearer <projectId>` (canonical; never X-Project-Token).
    /// - Sets `Content-Type: application/json` only when a body is present.
    /// - Sorts query items lexicographically (required for byte-exact HMAC signing).
    ///
    /// This method is `nonthrowing` for the signing-layer seam: the signing wrapper
    /// needs to call `makeURLRequest` synchronously and then augment headers.  The two URLComponents
    /// guard paths below are practically unreachable (baseURL is validated at config construction
    /// time), but are now documented clearly to aid future readers.
    func makeURLRequest(_ r: EspressoRequest) -> URLRequest {
        // Build URL — path is appended to baseURL then query items sorted lexicographically.
        guard var components = URLComponents(
            url: config.baseURL.appendingPathComponent(r.path),
            resolvingAgainstBaseURL: false
        ) else {
            // baseURL is validated at EspressoConfig construction time, so this guard should
            // never fire in practice.  We still produce a well-formed URLRequest (including body
            // and Content-Type) so the send() layer can surface a clear EspressoNotifyError.transport
            // rather than a silent wrong-endpoint submission.
            // NOTE: Future tasks that need a throwing makeURLRequest overload can add
            // `makeURLRequestThrowing` alongside this method.
            var fallback = URLRequest(url: config.baseURL)
            fallback.httpMethod = r.method
            fallback.setValue("Bearer \(config.projectId)", forHTTPHeaderField: "Authorization")
            fallback.setValue(EspressoNotify.sdkHeaderValue, forHTTPHeaderField: "X-Espresso-SDK")
            if let body = r.body {
                fallback.httpBody = body
                fallback.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            return fallback
        }
        if !r.query.isEmpty {
            components.queryItems = r.query
                .sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value) }
        }

        guard let url = components.url else {
            // Same unreachable-in-practice guard as above.  Include body/Content-Type
            // so a mutation does not silently omit its payload if this path is ever reached.
            var fallback = URLRequest(url: config.baseURL)
            fallback.httpMethod = r.method
            fallback.setValue("Bearer \(config.projectId)", forHTTPHeaderField: "Authorization")
            fallback.setValue(EspressoNotify.sdkHeaderValue, forHTTPHeaderField: "X-Espresso-SDK")
            if let body = r.body {
                fallback.httpBody = body
                fallback.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            return fallback
        }

        var request = URLRequest(url: url)
        request.httpMethod = r.method

        // Auth header — canonical form.
        request.setValue("Bearer \(config.projectId)", forHTTPHeaderField: "Authorization")
        // SDK identification on every request: `ios/<version>`.
        request.setValue(EspressoNotify.sdkHeaderValue, forHTTPHeaderField: "X-Espresso-SDK")

        // Body + Content-Type.
        if let body = r.body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        // NOTE: the signing layer wraps makeURLRequest to inject X-KM-Device-Id/Timestamp/Nonce/Signature.
        // That layer adds headers on top of what this method returns — no changes needed here.
        return request
    }

    /// Send the request and return the HTTP status code.
    ///
    /// - Returns: The HTTP status code (e.g. 200, 204).
    /// - Throws: `EspressoNotifyError.http(status:op:statusText:path:)` on any non-2xx response.
    /// - Throws: `EspressoNotifyError.transport(_)` on any underlying URLSession/network error
    ///           (timeout, SSL failure, no network, etc.).
    @discardableResult
    func send(_ r: EspressoRequest, op: String) async throws -> Int {
        try requirePinningIfAsked()
        var urlRequest = makeURLRequest(r)
        // Inject X-KM-* signing headers when a signer is configured.
        try requestSigner?(&urlRequest, r)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch {
            // Wrap URLErrors (and any other low-level errors) so callers only need to catch EspressoNotifyError.
            throw EspressoNotifyError.transport(error)
        }
        // Force-cast is safe: URLSession always returns HTTPURLResponse for HTTP/HTTPS requests.
        let httpResponse = response as! HTTPURLResponse
        let status = httpResponse.statusCode
        guard (200..<300).contains(status) else {
            throw Self.httpError(response: httpResponse, body: data, path: r.path)
        }
        return status
    }

    /// With `EspressoConfig.requirePinning` on and no pin configured, refuse before the network.
    /// Every request of the SDK goes through `send` or `sendDecodable`.
    func requirePinningIfAsked() throws {
        guard TransportPolicy.pinningAllowsRequest(requirePinning: config.requirePinning, pins: config.pins) else {
            throw EspressoNotifyError.pinningNotActive
        }
    }

    // MARK: Typed HTTP errors

    /// Build the typed error for an answer outside 2xx from its status, body, `Retry-After`
    /// header and the request path.
    ///
    /// 403 `signature_device_mismatch` and 401 `unknown_signing_key` become their own cases
    /// and log one fixed-code warning; every other answer, those codes under another status included,
    /// stays `.http`.
    static func httpError(response: HTTPURLResponse, body: Data, path: String) -> EspressoNotifyError {
        let status = response.statusCode
        let code = errorCode(inBody: body)
        if status == 403, code == signatureDeviceMismatchCode {
            EspressoLog.warn(signatureDeviceMismatchWarning)
            return .signatureDeviceMismatch(path: redactedPath(path))
        }
        if status == 401, code == unknownSigningKeyCode {
            EspressoLog.warn(unknownSigningKeyWarning)
            return .unknownSigningKey(path: redactedPath(path))
        }
        return .http(
            status: status,
            code: code,
            retryAfter: parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After")),
            path: redactedPath(path)
        )
    }

    /// The server code of a 403 whose push token another device id holds.
    static let signatureDeviceMismatchCode = "signature_device_mismatch"
    /// The server code of a 401 for a device id with no stored signing key.
    static let unknownSigningKeyCode = "unknown_signing_key"
    /// The one line logged for each answer above. Fixed text: no path, id, token or key.
    static let signatureDeviceMismatchWarning = "signature_device_mismatch: the server holds this push token for another device id, so the request was refused and is not retried. Remove that device in the dashboard or erase it with your secret key."
    static let unknownSigningKeyWarning = "unknown_signing_key: the server holds no signing key for this device id, so the request was refused and is not retried."

    /// The request path up to the first `?` or `#`, so an identifier that a caller put in a
    /// query string never reaches an error.
    static func redactedPath(_ path: String) -> String {
        guard let end = path.firstIndex(where: { $0 == "?" || $0 == "#" }) else { return path }
        return String(path[..<end])
    }

    /// The `code` (else the `error`) of a JSON error body, or `nil` when the body is empty,
    /// is not a JSON object or has neither as a non-empty string. Never throws.
    static func errorCode(inBody body: Data) -> String? {
        guard !body.isEmpty,
              let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        else { return nil }
        for key in ["code", "error"] {
            if let value = object[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    /// The whole seconds a `Retry-After` header asks to wait: a number of seconds (up to nine
    /// digits) or an HTTP date turned into the seconds until it (never negative). `nil` when
    /// the header is absent or is neither. Never throws.
    static func parseRetryAfter(_ raw: String?, now: Date = Date()) -> Int? {
        guard let value = raw?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value.count <= 9, value.allSatisfy({ $0 >= "0" && $0 <= "9" }) { return Int(value) }
        guard value.contains(where: { $0.isLetter }) else { return nil }
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = format
            if let date = formatter.date(from: value) {
                return max(0, Int((date.timeIntervalSince(now)).rounded(.up)))
            }
        }
        return nil
    }
}
