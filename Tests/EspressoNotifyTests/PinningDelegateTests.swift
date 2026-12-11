// TLS Certificate Pinning tests (PinningDelegate / EspressoPinning).
// TDD: failing tests written BEFORE implementation.
//
// Strategy: URLSessionDelegate-based SecTrust pinning cannot be unit-tested against
// a real SecTrust (requires a live TLS connection + SecTrust frame), so we test the
// logic units that the delegate delegates to:
//
//   1. PinningDelegate initialisation — empty pins ⇒ pass-through (never-throw).
//   2. enableEspressoPinning / disablePinning — never throw (nil/empty/bad config).
//   3. SPKI SHA-256 hash computation — known-good P-256 raw key → expected base64.
//   4. Constant-time comparison helper — matching and non-matching strings.
//   5. Pin normalisation — strip leading "sha256/" prefix if present (tolerance).
//   6. EspressoConfig.pins field acceptance — vazio, 1 pin, lista com prefixo.
//   7. PinningDelegate correctly handles non-ServerTrust challenges (pass-through).
//   8. PinningDelegate with empty pins always invokes .performDefaultHandling (never-throw).
//
// Real SecTrust / URLSession TLS tests require a live server or self-signed-cert test
// harness — those belong in integration tests, not the unit suite.

import XCTest
@testable import EspressoNotify

// MARK: - PinningDelegateTests

final class PinningDelegateTests: XCTestCase {

    // MARK: - 1. Empty-pins initialisation never throws

    func testEmptyPinsNeverThrows() {
        // PinningDelegate with no pins must be constructable without throwing.
        let delegate = PinningDelegate(pins: [], host: "api.espressonotify.com")
        XCTAssertNotNil(delegate)
    }

    // MARK: - 2. enableEspressoPinning / disablePinning never throw

    func testEnablePinningNeverThrows() {
        // Calling with a valid pin list must not throw or crash.
        EspressoPinning.enableEspressoPinning(
            pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            host: "api.espressonotify.com"
        )
        // disablePinning must reset to default-trust without throwing.
        EspressoPinning.disablePinning()
    }

    func testEnablePinningWithMalformedPinNeverThrows() {
        // Malformed (non-base64) pin must not crash. Falls back to disabled pinning.
        EspressoPinning.enableEspressoPinning(
            pins: ["not-valid-base64!!!"],
            host: "api.espressonotify.com"
        )
        EspressoPinning.disablePinning()
    }

    func testEnablePinningWithEmptyListNeverThrows() {
        // Empty list ⇒ pinning OFF (default-trust). Must not throw.
        EspressoPinning.enableEspressoPinning(pins: [], host: "api.espressonotify.com")
        EspressoPinning.disablePinning()
    }

    func testDisablePinningNeverThrows() {
        // Calling disablePinning without a prior enable must not throw.
        EspressoPinning.disablePinning()
        EspressoPinning.disablePinning() // idempotent
    }

    // MARK: - 3. SPKI SHA-256 hash computation

    /// Tests the SPKI-SHA256 helper with a known P-256 raw public key (65-byte uncompressed point).
    ///
    /// The helper receives the 65-byte raw EC point (as returned by SecKeyCopyExternalRepresentation
    /// for a P-256 key: 0x04 || X || Y), prepends the fixed P-256 SPKI ASN.1 header, hashes with
    /// SHA-256, and base64-encodes the result.
    ///
    /// We derive the expected value by independently computing:
    ///   SHA256(ecP256SpkiHeader + rawKeyBytes) → base64
    /// using CryptoKit directly in the test, then asserting equality.
    func testSpkiSha256ForKnownP256Key() throws {
        // 65-byte uncompressed P-256 point (0x04 || 32-byte X || 32-byte Y).
        // Using a deterministic byte sequence for the test — not a real key.
        var raw = Data(repeating: 0x00, count: 65)
        raw[0] = 0x04  // uncompressed point prefix
        // Fill X with 0x01..0x20, Y with 0x21..0x40 (arbitrary but deterministic)
        for i in 1...32 { raw[i] = UInt8(i) }
        for i in 1...32 { raw[32 + i] = UInt8(i + 32) }

        let computed = PinningDelegate.spkiSha256Base64(rawKey: raw, keyType: .ecP256)

        // Independently compute the expected value using CryptoKit.
        let expected = referenceSpkiSha256(rawKey: raw, header: ecP256SpkiHeaderBytes())
        XCTAssertEqual(computed, expected,
                       "SPKI-SHA256 must match CryptoKit reference computation")
    }

    // MARK: - 4. Constant-time comparison

    func testConstantTimeEqReturnsTrueForEqualStrings() {
        XCTAssertTrue(PinningDelegate.constantTimeEq("abc123==", "abc123=="))
    }

    func testConstantTimeEqReturnsFalseForDifferentStrings() {
        XCTAssertFalse(PinningDelegate.constantTimeEq("abc123==", "xyz789=="))
    }

    func testConstantTimeEqReturnsFalseForDifferentLengths() {
        XCTAssertFalse(PinningDelegate.constantTimeEq("short", "muchLongerStringThatDiffers"))
    }

    func testConstantTimeEqReturnsTrueForEmptyStrings() {
        XCTAssertTrue(PinningDelegate.constantTimeEq("", ""))
    }

    // MARK: - 5. Pin normalisation (strip "sha256/" prefix)

    func testPinNormalisationStripsPrefix() {
        let raw = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let withPrefix = "sha256/\(raw)"
        let normalised = PinningDelegate.normalisePin(withPrefix)
        XCTAssertEqual(normalised, raw,
                       "normalisePin must strip the 'sha256/' prefix (OkHttp-specific) so cross-platform config works")
    }

    func testPinNormalisationNopWhenNoPrefix() {
        let raw = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let normalised = PinningDelegate.normalisePin(raw)
        XCTAssertEqual(normalised, raw)
    }

    // MARK: - 6. EspressoConfig.pins field

    func testEspressoConfigAcceptsEmptyPins() {
        let cfg = EspressoConfig(projectId: "pk_test", pins: [])
        XCTAssertTrue(cfg.pins.isEmpty)
    }

    func testEspressoConfigAcceptsSinglePin() {
        let pin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let cfg = EspressoConfig(projectId: "pk_test", pins: [pin])
        XCTAssertEqual(cfg.pins, [pin])
    }

    func testEspressoConfigAcceptsMultiplePins() {
        let pins = [
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=",
        ]
        let cfg = EspressoConfig(projectId: "pk_test", pins: pins)
        XCTAssertEqual(cfg.pins, pins)
    }

    func testEspressoConfigPinsDefaultsToEmpty() {
        let cfg = EspressoConfig(projectId: "pk_test")
        XCTAssertTrue(cfg.pins.isEmpty,
                      "Default config must have empty pins (pinning OFF, default-trust)")
    }

    // MARK: - 7. PinningDelegate with empty pins uses default handling

    func testDelegateWithEmptyPinsInvokesDefaultHandling() {
        let delegate = PinningDelegate(pins: [], host: "api.espressonotify.com")
        var dispositionCaptured: URLSession.AuthChallengeDisposition?
        var credentialCaptured: URLCredential?

        // Simulate a server-trust challenge from the target host.
        // We use a fake URLAuthenticationChallenge with NSURLAuthenticationMethodServerTrust.
        // PinningDelegate with empty pins must ALWAYS invoke .performDefaultHandling.
        let challenge = makeFakeChallenge(method: NSURLAuthenticationMethodServerTrust,
                                          host: "api.espressonotify.com")
        delegate.urlSession(
            URLSession.shared,
            didReceive: challenge
        ) { disposition, credential in
            dispositionCaptured = disposition
            credentialCaptured = credential
        }

        XCTAssertEqual(dispositionCaptured, .performDefaultHandling,
                       "Empty pins must invoke .performDefaultHandling (never-throw default-trust)")
        XCTAssertNil(credentialCaptured)
    }

    // MARK: - 8. PinningDelegate ignores non-ServerTrust challenges

    func testDelegateIgnoresNonServerTrustChallenge() {
        let delegate = PinningDelegate(
            pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            host: "api.espressonotify.com"
        )
        var dispositionCaptured: URLSession.AuthChallengeDisposition?

        let challenge = makeFakeChallenge(
            method: NSURLAuthenticationMethodHTTPBasic,
            host: "api.espressonotify.com"
        )
        delegate.urlSession(URLSession.shared, didReceive: challenge) { disposition, _ in
            dispositionCaptured = disposition
        }

        XCTAssertEqual(dispositionCaptured, .performDefaultHandling,
                       "Non-ServerTrust challenges must always use .performDefaultHandling")
    }

    // MARK: - 9. PinningDelegate host mismatch uses default handling

    func testDelegateWithHostMismatchUsesDefaultHandling() {
        let delegate = PinningDelegate(
            pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            host: "api.espressonotify.com"
        )
        var dispositionCaptured: URLSession.AuthChallengeDisposition?

        // Challenge comes from a different host — must pass through.
        let challenge = makeFakeChallenge(
            method: NSURLAuthenticationMethodServerTrust,
            host: "other.example.com"
        )
        delegate.urlSession(URLSession.shared, didReceive: challenge) { disposition, _ in
            dispositionCaptured = disposition
        }

        XCTAssertEqual(dispositionCaptured, .performDefaultHandling,
                       "Host mismatch must invoke .performDefaultHandling (not cancel)")
    }

    // MARK: - 10. PinningDelegate with non-empty pins + correct host + nil serverTrust cancels

    /// When the OS cannot provide a SecTrust (protectionSpace.serverTrust is nil),
    /// the delegate MUST cancel (not pass-through) — the chain cannot be evaluated.
    ///
    /// Note: `URLProtectionSpace.serverTrust` is always `nil` in unit tests (no live TLS),
    /// so this test exercises the nil-trust guard at PinningDelegate.swift line ~105 for the
    /// NSURLAuthenticationMethodServerTrust + correct-host + non-empty-pins combination.
    func testDelegateWithNonEmptyPinsAndNilServerTrustCancels() {
        let delegate = PinningDelegate(
            pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            host: "api.espressonotify.com"
        )
        var dispositionCaptured: URLSession.AuthChallengeDisposition?

        // NSURLAuthenticationMethodServerTrust challenge from the correct host,
        // but serverTrust is nil (as is always the case in unit tests — no live SecTrust).
        let challenge = makeFakeChallenge(
            method: NSURLAuthenticationMethodServerTrust,
            host: "api.espressonotify.com"
        )
        // Confirm that protectionSpace.serverTrust is indeed nil in the test environment.
        XCTAssertNil(challenge.protectionSpace.serverTrust,
                     "Unit-test URLProtectionSpace.serverTrust must be nil (no live TLS)")

        delegate.urlSession(URLSession.shared, didReceive: challenge) { disposition, _ in
            dispositionCaptured = disposition
        }

        XCTAssertEqual(
            dispositionCaptured,
            .cancelAuthenticationChallenge,
            "Nil serverTrust with non-empty pins + correct host must cancel (cannot evaluate chain)"
        )
    }

    // MARK: - 11. PinningDelegate with includeSubdomains pins subdomain challenges

    func testDelegateWithIncludeSubdomainsPinsSubdomains() {
        let delegate = PinningDelegate(
            pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            host: "api.espressonotify.com",
            includeSubdomains: true
        )
        var disposition1: URLSession.AuthChallengeDisposition?
        var disposition2: URLSession.AuthChallengeDisposition?

        // Subdomain challenge — must be subject to pinning (not pass-through).
        // Since serverTrust is nil in unit tests, the result is .cancelAuthenticationChallenge
        // (not .performDefaultHandling), proving the host-match branch was entered.
        let subdomainChallenge = makeFakeChallenge(
            method: NSURLAuthenticationMethodServerTrust,
            host: "cdn.api.espressonotify.com"
        )
        delegate.urlSession(URLSession.shared, didReceive: subdomainChallenge) { d, _ in
            disposition1 = d
        }
        XCTAssertEqual(disposition1, .cancelAuthenticationChallenge,
                       "includeSubdomains: subdomain must enter the pinning path (cancel on nil trust)")

        // Unrelated host must still pass through regardless of includeSubdomains.
        let unrelatedChallenge = makeFakeChallenge(
            method: NSURLAuthenticationMethodServerTrust,
            host: "evil.com"
        )
        delegate.urlSession(URLSession.shared, didReceive: unrelatedChallenge) { d, _ in
            disposition2 = d
        }
        XCTAssertEqual(disposition2, .performDefaultHandling,
                       "includeSubdomains: unrelated host must still use default handling")
    }

    func testDelegateWithoutIncludeSubdomainsPassesThroughSubdomains() {
        let delegate = PinningDelegate(
            pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            host: "api.espressonotify.com",
            includeSubdomains: false
        )
        var dispositionCaptured: URLSession.AuthChallengeDisposition?

        // Subdomain challenge — must NOT be pinned when includeSubdomains is false.
        let subdomainChallenge = makeFakeChallenge(
            method: NSURLAuthenticationMethodServerTrust,
            host: "cdn.api.espressonotify.com"
        )
        delegate.urlSession(URLSession.shared, didReceive: subdomainChallenge) { d, _ in
            dispositionCaptured = d
        }
        XCTAssertEqual(dispositionCaptured, .performDefaultHandling,
                       "Without includeSubdomains, subdomain must use default handling (not pinned)")
    }

    // MARK: - 13. Pinning capabilities are reported correctly

    func testPinningEnabledCapabilityIsTrueAfterEnable() {
        EspressoPinning.enableEspressoPinning(
            pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            host: "api.espressonotify.com"
        )
        XCTAssertTrue(EspressoPinning.pinningEnabled,
                      "pinningEnabled must be true after enableEspressoPinning with non-empty pins")
        EspressoPinning.disablePinning()
    }

    func testPinningEnabledCapabilityIsFalseAfterDisable() {
        EspressoPinning.enableEspressoPinning(
            pins: ["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="],
            host: "api.espressonotify.com"
        )
        EspressoPinning.disablePinning()
        XCTAssertFalse(EspressoPinning.pinningEnabled,
                       "pinningEnabled must be false after disablePinning()")
    }

    func testPinningEnabledCapabilityIsFalseWhenEmptyPins() {
        EspressoPinning.enableEspressoPinning(pins: [], host: "api.espressonotify.com")
        XCTAssertFalse(EspressoPinning.pinningEnabled,
                       "pinningEnabled must be false when pins list is empty (default-trust)")
        EspressoPinning.disablePinning()
    }

    // MARK: - Helpers

    /// Compute the reference SPKI-SHA256-base64 using CryptoKit directly.
    /// This is the ground-truth against which `PinningDelegate.spkiSha256Base64` is verified.
    private func referenceSpkiSha256(rawKey: Data, header: Data) -> String {
        var spki = header
        spki.append(rawKey)
        // Use CryptoKit for the reference hash.
        // NOTE: importing CryptoKit here via the test target (which already has access to it
        // via EspressoNotify's transitive dep on CryptoKit).
        let hashBytes = sha256(spki)
        return Data(hashBytes).base64EncodedString()
    }

    /// SHA-256 using CommonCrypto (available everywhere, no import needed).
    private func sha256(_ data: Data) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA256(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest
    }

    /// The fixed 26-byte ASN.1 SPKI header for P-256 (secp256r1) keys.
    /// Used when wrapping the 65-byte uncompressed point into a SubjectPublicKeyInfo DER structure.
    private func ecP256SpkiHeaderBytes() -> Data {
        // SubjectPublicKeyInfo DER for P-256:
        // SEQUENCE {
        //   SEQUENCE { OID ecPublicKey, OID prime256v1 }
        //   BIT STRING (65 bytes + 0 unused-bits byte)
        // }
        let bytes: [UInt8] = [
            0x30, 0x59,       // SEQUENCE, 89 bytes total
            0x30, 0x13,       // SEQUENCE, 19 bytes (algorithm identifier)
            0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, // OID ecPublicKey
            0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, // OID prime256v1
            0x03, 0x42,       // BIT STRING, 66 bytes
            0x00,             // 0 unused bits
        ]
        return Data(bytes)
    }

    /// Build a fake URLAuthenticationChallenge with the given method and host.
    /// The protectionSpace's serverTrust will be nil (not a real SecTrust) — sufficient for
    /// testing default-handling and host-mismatch paths.
    private func makeFakeChallenge(
        method: String,
        host: String
    ) -> URLAuthenticationChallenge {
        let space = URLProtectionSpace(
            host: host,
            port: 443,
            protocol: "https",
            realm: nil,
            authenticationMethod: method
        )
        return URLAuthenticationChallenge(
            protectionSpace: space,
            proposedCredential: nil,
            previousFailureCount: 0,
            failureResponse: nil,
            error: nil,
            sender: FakeChallengeAuthSender()
        )
    }
}

// MARK: - FakeChallengeAuthSender

/// Minimal URLAuthenticationChallengeSender stub required to construct URLAuthenticationChallenge.
private final class FakeChallengeAuthSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) {}
    func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) {}
}

// Import CommonCrypto for the SHA-256 reference computation in tests.
import CommonCrypto

// feature: security.pinning
