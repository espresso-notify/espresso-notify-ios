// SigningTransportWrapper: wires SecureEnclaveRequestSigner into EspressoTransport.
//
// Approach: adds a requestSigner callback to EspressoTransport (via transport.requestSigner = ...)
// rather than intercepting at the EspressoTransporting protocol layer.  This avoids breaking
// any existing protocol conformances (test stubs, category transport, etc.) and ensures that
// ALL transport paths — send(), sendDecodable(), queue flush — inject signing headers through
// the same EspressoTransport instance already held by EspressoRuntime.
//
// Usage (EspressoRuntime.init):
//   let signer = SecureEnclaveRequestSigner(deviceId: deviceInfo.deviceId ?? "")
//   _ = SigningTransportWrapper(base: transport, signer: signer)
//   // transport.requestSigner is now configured; SigningTransportWrapper may be discarded.
//
// A request that cannot be signed while signing is on is NOT sent: the callback throws
// `EspressoNotifyError.signingUnavailable` and the transport sends nothing (fail closed). The one
// exception is `/v1/devices/register`: it is signed whenever it can be, and goes unsigned when it
// cannot, so a device with no usable key still registers (React Native parity).
//
// The class also conforms to EspressoTransporting so it can be used as a drop-in replacement
// in contexts that require the protocol (e.g. future test injection).

import Foundation

// MARK: - SigningTransportWrapper

/// Wires an `SecureEnclaveRequestSigner` into an `EspressoTransport` instance by setting
/// the transport's `requestSigner` callback.
///
/// After init, all calls through `base.send()` / `base.sendDecodable()` automatically inject
/// X-KM-Device-Id / X-KM-Timestamp / X-KM-Nonce / X-KM-Signature / X-KM-Sig-Alg headers
/// (except for exempt paths — see `SecureEnclaveRequestSigner.signHeaders`).
/// A register that cannot be signed is sent without them; any other request is not sent.
///
/// `@unchecked Sendable`: `base` and `signer` are both `@unchecked Sendable`.
/// The `requestSigner` closure is captured as `@Sendable`; no mutable state added here.
final class SigningTransportWrapper: EspressoTransporting, @unchecked Sendable {

    // MARK: - Dependencies

    /// The underlying transport whose `requestSigner` callback is configured at init.
    let base: EspressoTransport

    /// The ECDSA signer used to produce X-KM-* headers.
    let signer: any RequestSigning

    // MARK: - Init

    /// Configure `base.requestSigner` to inject X-KM-* signing headers before each request.
    ///
    /// - Parameters:
    ///   - base:   The production `EspressoTransport` instance.
    ///   - signer: The ECDSA signer to use.
    init(base: EspressoTransport, signer: any RequestSigning) {
        self.base   = base
        self.signer = signer

        // Wire the signing closure into the transport.
        // The closure is @Sendable and captures `signer` (which is @unchecked Sendable).
        // requestSigner is written once here (during EspressoRuntime.init) and only
        // read afterwards — the nonisolated(unsafe) annotation on the var is correct.
        base.requestSigner = { [signer] urlRequest, espressoRequest in
            do {
                guard let headers = try signer.signHeaders(
                    method:  espressoRequest.method,
                    path:    espressoRequest.path,
                    query:   espressoRequest.query,
                    body:    espressoRequest.body
                ) else {
                    // An exempt path (attestation) or an extension with no key: unsigned by design.
                    return
                }
                SigningHeaders.apply(headers, to: &urlRequest)
            } catch {
                if espressoRequest.path == "/v1/devices/register" {
                    EspressoLog.warn("the register could not be signed and goes unsigned: \(EspressoLog.describe(error))")
                    return
                }
                // Signing is on and the request could not be signed: never send it unsigned.
                EspressoLog.error("the request could not be signed and was not sent: \(EspressoLog.describe(error))")
                throw EspressoNotifyError.signingUnavailable
            }
        }
    }

    // MARK: - EspressoTransporting

    /// Delegates to `base.makeURLRequest(_:)`.
    func makeURLRequest(_ r: EspressoRequest) -> URLRequest {
        base.makeURLRequest(r)
    }

    /// Delegates to `base.send(_:op:)`.
    /// Because `base.requestSigner` is now set, the signing headers are injected
    /// inside `base.send()` before the network call is made.
    @discardableResult
    func send(_ r: EspressoRequest, op: String) async throws -> Int {
        try await base.send(r, op: op)
    }
}
