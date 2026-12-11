// Apple App Attest.
//
// `EspressoNotify.attest()` proves to the backend that this is a genuine copy of the app on a real
// Apple device. The chain, in the order the backend verifier expects it:
//
//   1. the device must support App Attest (`DCAppAttestService.isSupported`: a real device, iOS 14+),
//      else `EspressoNotifyError.attestationUnavailable("app_attest_unsupported")` and nothing is sent;
//   2. `POST /v1/attest/challenge {device_id}` -> `{challenge, expires_in_seconds}`: a single-use
//      challenge, valid for 5 minutes;
//   3. a key in the Secure Enclave (`generateKey()`), kept until it is attested: Apple attests a key
//      once, so a key whose attestation failed is thrown away, except after a server outage;
//   4. `attestKey(keyId, clientDataHash: SHA-256(challenge, a line feed, device id, a line feed, kid))`,
//      the bytes as UTF-8: the proof is bound to this device and its signing key, so it cannot be moved to
//      another device id. The kid is the lowercase hex SHA-256 of the SPKI DER bytes of the signing key, empty
//      when the SDK has none. The backend rebuilds the same bytes from the body of `/v1/attest/verify` and the
//      key it holds for the device to check the nonce inside the attestation (a proof over the challenge alone
//      is still accepted, and counted per network in a project in the hard mode);
//   5. `POST /v1/attest/verify {device_id, provider: "apple-appattest", challenge, key_id,
//      attestation}` (key id and attestation in standard base64) -> `{attested, environment}`.
//
// The server flags the device's signing key as attested; from then on a project with
// `require_attestation` accepts its identity writes (identify, unregister, metadata). Both routes
// are exempt from request signing: they are the bootstrap. The backend does not verify a per-request
// assertion today (a documented follow-up), so the SDK attaches none;
// `generateAssertion` is on the service seam for the day it does.
//
// Plan: device attestation is an ENTERPRISE feature. A 402 `feature_not_available` is reported as
// `attestationUnavailable("feature_not_available")`, which an app can ignore, not as a failure.
//
// Tests run the whole chain with a fake `AppAttestServicing`; the real device is
// exercised by a test on hardware.

import Foundation
import CryptoKit
#if canImport(DeviceCheck)
import DeviceCheck
#endif

// MARK: - The seam over DCAppAttestService

/// What the chain needs from `DCAppAttestService`.
protocol AppAttestServicing: Sendable {
    var isSupported: Bool { get }
    /// A new key in the Secure Enclave; returns its id (base64 of the SHA-256 of the public key).
    func generateKey() async throws -> String
    /// The attestation object (CBOR) of a key, bound to `clientDataHash`.
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data
    /// An assertion (CBOR) of a request, signed with an attested key.
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data
}

/// `DCAppAttestService` itself.
struct LiveAppAttestService: AppAttestServicing {
    #if canImport(DeviceCheck)
    var isSupported: Bool { DCAppAttestService.shared.isSupported }
    func generateKey() async throws -> String { try await DCAppAttestService.shared.generateKey() }
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.attestKey(keyId, clientDataHash: clientDataHash)
    }
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.generateAssertion(keyId, clientDataHash: clientDataHash)
    }
    #else
    var isSupported: Bool { false }
    func generateKey() async throws -> String { throw EspressoNotifyError.attestationUnavailable("app_attest_unsupported") }
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data { throw EspressoNotifyError.attestationUnavailable("app_attest_unsupported") }
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data { throw EspressoNotifyError.attestationUnavailable("app_attest_unsupported") }
    #endif
}

// MARK: - The chain

struct AppAttestProvider: Sendable {

    /// The provider name the backend expects in `/v1/attest/verify`.
    static let providerName = "apple-appattest"

    /// Answer of `POST /v1/attest/challenge`.
    struct Challenge: Decodable { let challenge: String }

    /// Answer of `POST /v1/attest/verify`.
    struct Verdict: Decodable {
        let attested: Bool
        let environment: String?
    }

    let service: any AppAttestServicing
    let transport: any EspressoTransportingWithBody
    let keychain: KeychainStore
    /// The signing key whose kid the proof names. `nil` when signing is off: the kid is then empty.
    var signingKey: (any SigningKeyProviding)? = nil

    /// The bytes an App Attest proof of `deviceId` is built over: the challenge, the device id and the kid of the
    /// signing key (the base64 SPKI DER in `signingPublicKey`), one per line. The kid is the lowercase hex SHA-256
    /// of the DER bytes, empty when there is no key.
    static func clientData(challenge: String, deviceId: String, signingPublicKey: String?) -> Data {
        var kid = ""
        if let signingPublicKey, let der = Data(base64Encoded: signingPublicKey), !der.isEmpty {
            kid = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        }
        return Data("\(challenge)\n\(deviceId)\n\(kid)".utf8)
    }

    /// Run the chain for `deviceId` and return what the server answered.
    ///
    /// - Throws: `EspressoNotifyError.attestationUnavailable` when the device cannot attest
    ///   (nothing was sent) or the plan does not include attestation (402), and the typed `.http` /
    ///   `.transport` error of any other failing call (401 `attestation_failed`, 409
    ///   `device_not_registered`, 412 `attestation_not_configured`, 503 ...).
    func attest(deviceId: String) async throws -> EspressoNotify.Attestation {
        // 1. A simulator, a Mac without the Secure Enclave or an old iOS cannot: say so before any request.
        guard service.isSupported else { throw EspressoNotifyError.attestationUnavailable("app_attest_unsupported") }

        // 2. The challenge.
        let challenge: Challenge = try await send(
            "/v1/attest/challenge", ["device_id": deviceId], op: "attestChallenge")

        // 3. The key: the pending one, else a new one.
        let keyId: String
        if let pending = keychain.string(forKey: KeychainStore.Keys.appAttestKeyId), !pending.isEmpty {
            keyId = pending
        } else {
            keyId = try await device { try await service.generateKey() }
            keychain.set(keyId, forKey: KeychainStore.Keys.appAttestKeyId)
        }

        // 4. The attestation, bound to the challenge, the device and its signing key.
        let publicKey = try? signingKey?.getPublicKeyBase64()
        let clientDataHash = Data(SHA256.hash(data: Self.clientData(
            challenge: challenge.challenge, deviceId: deviceId, signingPublicKey: publicKey)))
        let attestation: Data
        do {
            attestation = try await device { try await service.attestKey(keyId, clientDataHash: clientDataHash) }
        } catch {
            // Apple attests a key once: after any failure but a server outage the key is not reusable.
            if !Self.isServerOutage(error) { keychain.delete(forKey: KeychainStore.Keys.appAttestKeyId) }
            throw error
        }

        // The key is spent now: Apple attests a key once, so the next `attest()` makes a new one,
        // whatever the server answers.
        keychain.delete(forKey: KeychainStore.Keys.appAttestKeyId)

        // 5. The verdict.
        let body: [String: Any] = [
            "device_id": deviceId,
            "provider": Self.providerName,
            "challenge": challenge.challenge,
            "key_id": keyId,
            "attestation": attestation.base64EncodedString(),
        ]
        let verdict: Verdict = try await send("/v1/attest/verify", body, op: "attestVerify")
        return EspressoNotify.Attestation(attested: verdict.attested, environment: verdict.environment)
    }

    // MARK: - private

    private func send<T: Decodable>(_ path: String, _ body: [String: Any], op: String) async throws -> T {
        let data = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        do {
            return try await transport.sendDecodable(EspressoRequest(method: "POST", path: path, body: data), op: op)
        } catch EspressoNotifyError.http(402, let code, _, _) {
            // ENTERPRISE only: not a failure of the app, a plan that does not include attestation.
            throw EspressoNotifyError.attestationUnavailable(code ?? "feature_not_available")
        }
    }

    /// A failure of `DCAppAttestService` becomes the typed error; the SDK's own errors pass.
    private func device<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() }
        catch let error as EspressoNotifyError { throw error }
        catch { throw EspressoNotifyError.attestationUnavailable(Self.code(of: error)) }
    }

    /// `DCError` codes: 0 unknown, 1 feature unsupported, 2 invalid input, 3 invalid key, 4 server unavailable.
    private static func code(of error: Error) -> String {
        #if canImport(DeviceCheck)
        if let dc = error as? DCError {
            switch dc.code {
            case .featureUnsupported: return "app_attest_unsupported"
            case .invalidKey: return "app_attest_invalid_key"
            case .serverUnavailable: return "app_attest_server_unavailable"
            default: return "app_attest_failed"
            }
        }
        #endif
        return "app_attest_failed"
    }

    private static func isServerOutage(_ error: Error) -> Bool {
        if case EspressoNotifyError.attestationUnavailable(let code) = error { return code == "app_attest_server_unavailable" }
        return false
    }
}
