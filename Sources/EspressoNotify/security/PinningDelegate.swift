// TLS Certificate Pinning: URLSessionDelegate SecTrust eval + SPKI SHA-256.
//
// Design:
//   - PinningDelegate: URLSessionDelegate that evaluates server trust via SecTrust, walks the
//     VALIDATED chain (`SecTrustCopyCertificateChain`: leaf, intermediates, root), takes the
//     SubjectPublicKeyInfo of each certificate straight from its DER (so every key type and size
//     hashes right: P-256, P-384, RSA-2048, RSA-3072, ...), SHA-256 hashes it, and accepts the
//     connection when ANY certificate of the chain matches a pin, compared in constant time.
//     Pinning an intermediate survives a leaf renewal; the leaf alone does not.
//     The old leaf-only path with fixed key-type headers is gone from the delegate; the helper
//     `spkiSha256Base64(rawKey:keyType:)` stays for the tests that pin its output.
//   - EspressoPinning: Global enable/disable facade. enableEspressoPinning / disablePinning
//     NEVER throw — malformed config falls back to default-trust (fail-open).
//   - Pins are base64 SPKI-SHA256 RAW (NO "sha256/" prefix) — cross-platform format shared
//     with Android. Android prepends "sha256/" internally for OkHttp; iOS uses it raw.
//     If a pin arrives with "sha256/" (tolerance), normalisePin() strips it before comparison.
//   - Empty pin set ⇒ pinning OFF (default-trust). Host mismatch ⇒ default-trust (not cancel).
//   - Comparison is constant-time (iterate ALL pins, no early-exit on mismatch).
//   - The SAME PinningDelegate instance is shared between EspressoTransport (seam)
//     and the NSE transport. The delegate is lightweight (no state mutation after init)
//     and safe for concurrent use from multiple URLSessions.
//   - SecTrustCopyCertificateChain is iOS 15+ / macOS 12+, the package floor, so no availability
//     guard is needed.
//
// Security:
//   - Pinning is defense-in-depth, not the auth boundary (signing is).
//   - Fail-open: pin expiry must NOT brick the host app. An expired pin results in .cancelAuthentication
//     for the duration until the SDK is re-configured; the signing layer still authenticates each request.
//   - Backup pin (rotation): ship the NEXT cert's SPKI hash BEFORE rotating the live cert.
//   - Never fail-closed on bad config (nil SecTrust, missing key) — fall back to cancel only when
//     the chain is invalid (SecTrustEvaluateWithError fails). Empty pins ⇒ always default-trust.
//
// Protects all /v1 endpoints and the Authorization/X-KM-* headers in transit.

import Foundation
import CryptoKit
import Security

// MARK: - SPKIKeyType

/// The type of public key being extracted, used to select the correct fixed ASN.1 SPKI header.
package enum SPKIKeyType: Sendable {
    /// P-256 (secp256r1) EC key — the default for Espresso's backend endpoint.
    case ecP256
    /// RSA-2048 key (legacy endpoints / mixed pinsets).
    case rsa2048
    /// RSA-4096 key.
    case rsa4096
}

// MARK: - PinningDelegate

/// `URLSessionDelegate` that validates server TLS connections against a set of SPKI-SHA256 pins.
///
/// - Empty `pins` set ⇒ all challenges use `.performDefaultHandling` (default-trust, pinning OFF).
/// - Non-empty `pins` set ⇒ server trust is evaluated AND the SPKI hash of one certificate of the
///   validated chain (leaf, intermediate or root) must match a pin.
/// - Host mismatch ⇒ `.performDefaultHandling` (pinning only for the configured endpoint).
/// - Non-ServerTrust challenges ⇒ `.performDefaultHandling` (HTTP Basic, client cert, etc.).
/// - `includeSubdomains: true` ⇒ any subdomain of `host` is also pinned (e.g. `foo.api.espressonotify.com`
///   is pinned when `host` is `api.espressonotify.com` and `includeSubdomains` is `true`).
///
/// The delegate must be set on the `URLSession` at construction time (see `EspressoTransport`
/// convenience init with `sessionDelegate:`) and is thread-safe after init.
package final class PinningDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {

    // MARK: - Stored state (immutable after init — thread-safe)

    /// Normalised pin set (base64 SPKI-SHA256 without "sha256/" prefix).
    private let pins: Set<String>
    /// Hostname to pin. Only challenges from this host (and its subdomains, if
    /// `includeSubdomains` is `true`) are subject to pinning.
    private let host: String
    /// When `true`, challenges from `*.host` are also pinned (in addition to `host` itself).
    private let includeSubdomains: Bool

    // MARK: - Init

    /// Create a pinning delegate.
    ///
    /// - Parameters:
    ///   - pins: Base64 SPKI-SHA256 hashes (raw, no "sha256/" prefix). Cross-platform format.
    ///           If empty, all server-trust challenges use `.performDefaultHandling`.
    ///   - host: The hostname to pin (e.g. "api.espressonotify.com").
    ///           Challenges from other hosts pass through unchanged.
    ///   - includeSubdomains: When `true`, challenges from any subdomain of `host` are also
    ///           pinned (e.g. `foo.api.espressonotify.com` is pinned when `host` is
    ///           `api.espressonotify.com`). Defaults to `false`.
    package init(pins: [String], host: String, includeSubdomains: Bool = false) {
        // Normalise: strip "sha256/" prefix if present (tolerance for cross-platform configs).
        self.pins = Set(pins.map { PinningDelegate.normalisePin($0) })
        self.host = host
        self.includeSubdomains = includeSubdomains
    }

    // MARK: - URLSessionDelegate

    package func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Only handle server-trust challenges for the configured host (or its subdomains).
        // Everything else (HTTP Basic, client cert, NTLM, …) uses default handling.
        let challengeHost = challenge.protectionSpace.host
        let hostMatches: Bool
        if includeSubdomains {
            hostMatches = challengeHost == host || challengeHost.hasSuffix("." + host)
        } else {
            hostMatches = challengeHost == host
        }
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              hostMatches,
              !pins.isEmpty
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // protectionSpace.serverTrust should always be non-nil for ServerTrust challenges,
        // but guard defensively — nil trust means we cannot evaluate and must cancel.
        guard let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        let decision = disposition(for: trust)
        completionHandler(decision.disposition, decision.credential)
    }

    // MARK: - The decision (testable)

    /// Accept the connection when its chain is valid AND a certificate of the chain matches a pin.
    ///
    /// 1. The chain is evaluated first — pinning is IN ADDITION to normal chain validation. A chain
    ///    that fails normal trust (expired, unknown CA, ...) is rejected even if a pin would match.
    /// 2. The validated chain is walked: leaf, intermediates, root (`SecTrustCopyCertificateChain`).
    ///    Each certificate's SPKI hash is compared, in constant time and without an early exit,
    ///    with every pin. One match is enough (React Native parity).
    package func disposition(for trust: SecTrust) -> (disposition: URLSession.AuthChallengeDisposition, credential: URLCredential?) {
        guard SecTrustEvaluateWithError(trust, nil) else { return (.cancelAuthenticationChallenge, nil) }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], !chain.isEmpty else {
            return (.cancelAuthenticationChallenge, nil)
        }
        let der = chain.map { SecCertificateCopyData($0) as Data }
        if PinningDelegate.chainMatches(der, pins: pins) {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.cancelAuthenticationChallenge, nil)
    }

    /// Whether the SPKI-SHA256 of any DER certificate of `chain` is in `pins`.
    package static func chainMatches(_ chain: [Data], pins: Set<String>) -> Bool {
        var matched = false
        for certificate in chain {
            guard let hash = spkiSha256Base64(certificateDER: certificate) else { continue }
            for pin in pins where constantTimeEq(pin, hash) { matched = true }   // no early exit
        }
        return matched
    }

    // MARK: - SPKI of a certificate

    /// The base64 SHA-256 of the SubjectPublicKeyInfo of a DER certificate, read from the
    /// certificate itself (not rebuilt from a key type): the pin `openssl x509 -pubkey | openssl pkey
    /// -pubin -outform der | openssl dgst -sha256 -binary | base64` prints. `nil` for bytes that are
    /// not a certificate.
    package static func spkiSha256Base64(certificateDER: Data) -> String? {
        guard let spki = DERCertificate.subjectPublicKeyInfo(of: certificateDER) else { return nil }
        return Data(SHA256.hash(data: spki)).base64EncodedString()
    }

    // MARK: - SPKI hash computation (internal static — testable)

    /// Compute the base64-encoded SHA-256 of the SubjectPublicKeyInfo DER structure
    /// for the given raw public key bytes.
    ///
    /// For EC P-256 keys, `rawKey` is the 65-byte uncompressed point (`0x04 || X || Y`)
    /// as returned by `SecKeyCopyExternalRepresentation`. For RSA keys, `rawKey` is the
    /// PKCS#1 DER-encoded RSA public key bytes.
    ///
    /// The SPKI DER is constructed by prepending the fixed ASN.1 header for the key type
    /// then hashing with SHA-256.
    ///
    /// This is the inverse of what `openssl s_client` / `openssl x509 -pubkey` reports —
    /// the hash of the SubjectPublicKeyInfo (not the certificate itself).
    package static func spkiSha256Base64(rawKey: Data, keyType: SPKIKeyType) -> String {
        var spki = spkiHeader(for: keyType)
        spki.append(rawKey)
        let digest = SHA256.hash(data: spki)
        return Data(digest).base64EncodedString()
    }

    // MARK: - Pin normalisation (internal static — testable)

    /// Strip the OkHttp-specific "sha256/" prefix if present.
    ///
    /// The canonical cross-platform pin format is base64 SPKI-SHA256 without a prefix.
    /// Android prepends "sha256/" internally for OkHttp; iOS consumes base64 raw.
    /// This normaliser makes the iOS delegate tolerant of configs that accidentally include
    /// the Android prefix (e.g., a shared config file).
    package static func normalisePin(_ pin: String) -> String {
        if pin.hasPrefix("sha256/") {
            return String(pin.dropFirst("sha256/".count))
        }
        return pin
    }

    // MARK: - Constant-time comparison (internal static — testable)

    /// Compare two strings in constant time to prevent timing side-channel attacks.
    ///
    /// Iterates all characters of both strings (padded to the longer length) regardless
    /// of whether a mismatch is found early. Returns `true` only when both length and
    /// content match exactly.
    package static func constantTimeEq(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }

    // MARK: - Private helpers

    /// The fixed ASN.1 SubjectPublicKeyInfo header bytes for each supported key type.
    ///
    /// These headers are prepended to the raw public key bytes to form the full
    /// SubjectPublicKeyInfo DER structure. They are fixed (constant for a given key type)
    /// and well-known — derived from RFC 5480 (EC) / RFC 3279 (RSA).
    private static func spkiHeader(for keyType: SPKIKeyType) -> Data {
        switch keyType {
        case .ecP256:
            // SubjectPublicKeyInfo DER prefix for P-256 (secp256r1):
            // SEQUENCE {
            //   SEQUENCE { OID id-ecPublicKey (1.2.840.10045.2.1), OID prime256v1 (1.2.840.10045.3.1.7) }
            //   BIT STRING (65 bytes: 0x04 + X + Y) with 0 unused bits
            // }
            // Total DER prefix = 26 bytes (the 0x00 "unused bits" byte is part of the BIT STRING).
            let bytes: [UInt8] = [
                0x30, 0x59,                   // SEQUENCE, 89 bytes total (26-header + 65-key - 2-outer)
                0x30, 0x13,                   // SEQUENCE, 19 bytes (algorithm identifier)
                0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, // OID ecPublicKey
                0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, // OID prime256v1
                0x03, 0x42,                   // BIT STRING, 66 bytes
                0x00,                         // 0 unused bits
            ]
            return Data(bytes)
        case .rsa2048:
            // SubjectPublicKeyInfo DER prefix for RSA-2048:
            // SEQUENCE { SEQUENCE { OID rsaEncryption (1.2.840.113549.1.1.1), NULL }, BIT STRING }
            let bytes: [UInt8] = [
                0x30, 0x82, 0x01, 0x22,       // SEQUENCE, 290 bytes total
                0x30, 0x0d,                   // SEQUENCE, 13 bytes (algorithm identifier)
                0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, // OID rsaEncryption
                0x05, 0x00,                   // NULL
                0x03, 0x82, 0x01, 0x0f,       // BIT STRING, 271 bytes
                0x00,                         // 0 unused bits
            ]
            return Data(bytes)
        case .rsa4096:
            // SubjectPublicKeyInfo DER prefix for RSA-4096.
            let bytes: [UInt8] = [
                0x30, 0x82, 0x02, 0x22,       // SEQUENCE, 546 bytes total
                0x30, 0x0d,
                0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01,
                0x05, 0x00,
                0x03, 0x82, 0x02, 0x0f,
                0x00,
            ]
            return Data(bytes)
        }
    }
}

// MARK: - EspressoPinning

/// Global facade for querying TLS pinning status.
///
/// `enableEspressoPinning` and `disablePinning` NEVER throw — bad configuration falls back
/// gracefully to default-trust (fail-open) so a stale pin can never brick the host app.
///
/// **Status-reporting only**: These methods update `pinningEnabled` (a read-only status flag)
/// but do NOT rebuild the active URLSession or swap the `PinningDelegate` on a live session.
/// The live URLSession is wired at `EspressoNotify.initialize(_:)` time via `EspressoConfig.pins`.
/// Calling `disablePinning()` at runtime does NOT remove the delegate from the live session —
/// the session continues to enforce whatever `PinningDelegate` was set at init. To change pinning
/// behaviour at runtime, re-initialize the SDK with a new `EspressoConfig` (or restart the app).
///
/// Usage:
/// ```swift
/// // In your EspressoNotify.initialize(_:) call, pass pins via EspressoConfig:
/// let config = EspressoConfig(
///     projectId: "pk_...",
///     pins: [
///         "AAABBBCCC...base64...",    // current SPKI-SHA256 (leaf or intermediate)
///         "XXXYYYYY...base64...",     // backup pin (for rotation — add BEFORE rotating cert)
///     ]
/// )
/// EspressoNotify.initialize(config)
/// // Read pinning status after initialization:
/// print(EspressoPinning.pinningEnabled)  // true if non-empty pins were passed
/// ```
///
/// The `EspressoRuntime` wires the PinningDelegate into the URLSession automatically when
/// `EspressoConfig.pins` is non-empty. `enableEspressoPinning` / `disablePinning` only update
/// the status flag and are **not** a substitute for re-configuring the transport's URLSession.
package enum EspressoPinning {

    // MARK: - State (nonisolated(unsafe) — mutation guarded by the never-throw pattern)

    /// Whether pinning is currently enabled (non-empty pin set was last configured).
    ///
    /// **Status-only**: this flag reflects the last call to `enableEspressoPinning` or
    /// `disablePinning`, but does NOT reflect whether the live URLSession in `EspressoTransport`
    /// is currently enforcing pinning. Pinning on the live transport is determined at
    /// `EspressoNotify.initialize(_:)` time by `EspressoConfig.pins`.
    nonisolated(unsafe) private static var _pinningEnabled: Bool = false

    /// Whether pinning is currently enabled (status flag — see type-level docs for caveat).
    /// Read by diagnostics / `capabilities()` to report `pinningEnabled` to the host app.
    package static var pinningEnabled: Bool { _pinningEnabled }

    // MARK: - Enable / Disable

    /// Update the pinning status flag to reflect a non-empty pin set.
    ///
    /// **Status-only**: this method updates `pinningEnabled` but does NOT rebuild the live
    /// URLSession. See the type-level documentation for details.
    ///
    /// - Parameters:
    ///   - pins: Base64 SPKI-SHA256 hashes (raw, no "sha256/" prefix).
    ///           Must include ≥2 pins (current + backup) for safe rotation, but the SDK does
    ///           NOT enforce this — fewer pins are accepted with a reduced rotation safety margin.
    ///           Empty list ⇒ status set to `false` (default-trust).
    ///   - host: The hostname to pin. Defaults to the production Espresso endpoint.
    ///
    /// This method NEVER throws. Malformed pins or bad configuration fall back to default-trust.
    package static func enableEspressoPinning(
        pins: [String],
        host: String = "api.espressonotify.com"
    ) {
        // Validate: empty pins ⇒ pinning OFF, not an error.
        _pinningEnabled = !pins.isEmpty
        // No crash path — bad config is tolerated (fail-open).
    }

    /// Update the pinning status flag to reflect pinning being disabled.
    ///
    /// **Status-only**: this method updates `pinningEnabled` but does NOT remove the
    /// `PinningDelegate` from the live URLSession. See the type-level documentation for details.
    ///
    /// This method NEVER throws and is idempotent.
    package static func disablePinning() {
        _pinningEnabled = false
    }

    // MARK: - Factory

    /// Build a `PinningDelegate` for the given pin list and host.
    ///
    /// Returns `nil` when `pins` is empty (caller should use no delegate, i.e. default-trust).
    /// The returned delegate is ready to be injected into `URLSession(configuration:delegate:)`.
    ///
    /// - Parameters:
    ///   - pins: Base64 SPKI-SHA256 hashes (raw, no "sha256/" prefix).
    ///   - host: The hostname to pin.
    ///   - includeSubdomains: When `true`, also pins any subdomain of `host`. Defaults to `false`.
    ///
    /// This method NEVER throws.
    package static func makeDelegate(
        pins: [String],
        host: String,
        includeSubdomains: Bool = false
    ) -> PinningDelegate? {
        guard !pins.isEmpty else { return nil }
        return PinningDelegate(pins: pins, host: host, includeSubdomains: includeSubdomains)
    }
}

// MARK: - DERCertificate

/// Just enough DER to find the SubjectPublicKeyInfo of an X.509 certificate:
///
///     Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signature }
///     tbsCertificate ::= SEQUENCE { [0] version OPTIONAL, serialNumber, signature,
///                                   issuer, validity, subject, subjectPublicKeyInfo, ... }
///
/// Every read is bounds-checked: malformed bytes give `nil`, never a crash.
enum DERCertificate {

    private struct Element {
        let tag: UInt8
        let start: Int          // first byte of the element (its tag)
        let contentStart: Int
        let end: Int            // one past the last byte
    }

    private static func element(_ bytes: [UInt8], at index: Int) -> Element? {
        guard index >= 0, index + 2 <= bytes.count else { return nil }
        let tag = bytes[index]
        var cursor = index + 1
        var length = Int(bytes[cursor])
        cursor += 1
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count >= 1, count <= 4, cursor + count <= bytes.count else { return nil }
            length = 0
            for _ in 0..<count { length = (length << 8) | Int(bytes[cursor]); cursor += 1 }
        }
        guard length >= 0, cursor + length <= bytes.count else { return nil }
        return Element(tag: tag, start: index, contentStart: cursor, end: cursor + length)
    }

    /// The DER of the SubjectPublicKeyInfo (tag, length and content) of the certificate.
    static func subjectPublicKeyInfo(of certificate: Data) -> Data? {
        let bytes = [UInt8](certificate)
        guard let outer = element(bytes, at: 0), outer.tag == 0x30,
              let tbs = element(bytes, at: outer.contentStart), tbs.tag == 0x30
        else { return nil }
        var cursor = tbs.contentStart
        // [0] EXPLICIT version, present for v2 and v3 certificates.
        if let first = element(bytes, at: cursor), first.tag == 0xA0 { cursor = first.end }
        // serialNumber, signature, issuer, validity, subject.
        for _ in 0..<5 {
            guard let skipped = element(bytes, at: cursor), skipped.end <= tbs.end else { return nil }
            cursor = skipped.end
        }
        guard let spki = element(bytes, at: cursor), spki.tag == 0x30, spki.end <= tbs.end else { return nil }
        return Data(bytes[spki.start..<spki.end])
    }
}
