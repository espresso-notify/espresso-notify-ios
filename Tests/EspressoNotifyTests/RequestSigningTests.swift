// RequestSigningTests: pure-helper unit tests for SecureEnclaveRequestSigner.
//
// These tests exercise static helpers only (no Secure Enclave, no network, no Keychain).
// All helpers are declared `internal` on SecureEnclaveRequestSigner so @testable import
// provides access.
//
// Coverage:
//   - derToP1363_knownDER_produces64Bytes         — 70-byte DER → 64-byte P1363
//   - derToP1363_leadingZeroPadding               — short r/s padded to 32 bytes each
//   - goQueryEscape_space_becomesPlus             — " " → "+"
//   - goQueryEscape_tilde_isUnescaped             — "~" → "~"
//   - goQueryEscape_asterisk_isEscaped            — "*" → "%2A"
//   - buildSortedQuery_sortsByKeyBytewise         — keys sorted by UTF-8 byte order
//   - buildSortedQuery_empty_returnsEmptyString   — empty map → ""
//   - sha256Hex_emptyData_knownHash               — SHA-256("") known hex
//   - buildCanonical_has7Lines                    — 7 newline-delimited fields
//   - pathNotLowercased_inCanonical               — path case preserved verbatim

import XCTest
@testable import EspressoNotify

final class RequestSigningTests: XCTestCase {

    // MARK: - derToP1363_knownDER_produces64Bytes

    /// A minimal valid 70-byte DER ECDSA-P256 signature:
    ///   30 44          SEQUENCE, length 68
    ///     02 20        INTEGER r, length 32
    ///     <32 bytes>
    ///     02 20        INTEGER s, length 32
    ///     <32 bytes>
    func test_RS1_derToP1363_knownDER_produces64Bytes() {
        var der = Data([0x30, 0x44, 0x02, 0x20])
        der += Data(repeating: 0xAB, count: 32)   // r (32 bytes, no leading 0x00 needed)
        der += Data([0x02, 0x20])
        der += Data(repeating: 0xCD, count: 32)   // s
        XCTAssertEqual(der.count, 70, "test DER should be 70 bytes")

        let p1363 = SecureEnclaveRequestSigner.derToP1363(der)
        XCTAssertEqual(p1363.count, 64, "P1363 output must be 64 bytes (32+32)")
    }

    // MARK: - derToP1363_leadingZeroPadding

    /// When r is only 31 bytes in DER (MSB=0, no padding needed in DER but shorter),
    /// the P1363 output should left-pad r to 32 bytes with a 0x00 byte.
    func test_RS2_derToP1363_leadingZeroPadding() {
        // DER with 31-byte r and 32-byte s:
        //   30 43        SEQUENCE, length 67
        //     02 1f      INTEGER r, length 31
        //     <31 bytes>
        //     02 20      INTEGER s, length 32
        //     <32 bytes>
        var der = Data([0x30, 0x43, 0x02, 0x1F])
        der += Data(repeating: 0x7F, count: 31)  // r: 31 bytes (MSB clear, valid for DER)
        der += Data([0x02, 0x20])
        der += Data(repeating: 0xEE, count: 32)  // s: 32 bytes
        XCTAssertEqual(der.count, 69, "test DER should be 69 bytes")

        let p1363 = SecureEnclaveRequestSigner.derToP1363(der)
        XCTAssertEqual(p1363.count, 64, "P1363 must be 64 bytes even with short r")

        // First byte of r component should be 0x00 (padding)
        XCTAssertEqual(p1363[0], 0x00, "Short r should be left-padded with 0x00")
        // Second byte of r should be 0x7F (first actual r byte)
        XCTAssertEqual(p1363[1], 0x7F, "Second byte of padded r should be 0x7F")
        // s component starts at byte 32
        XCTAssertEqual(p1363[32], 0xEE, "s component starts at byte 32")
    }

    // MARK: - goQueryEscape_space_becomesPlus

    func test_RS3_goQueryEscape_space_becomesPlus() {
        let result = SecureEnclaveRequestSigner.goQueryEscape("hello world")
        XCTAssertEqual(result, "hello+world")
    }

    // MARK: - goQueryEscape_tilde_isUnescaped

    /// "~" is in the unreserved set (Go url.QueryEscape also leaves it unescaped per RFC 3986).
    func test_RS4_goQueryEscape_tilde_isUnescaped() {
        let result = SecureEnclaveRequestSigner.goQueryEscape("~")
        XCTAssertEqual(result, "~", "tilde must not be percent-encoded")
    }

    // MARK: - goQueryEscape_asterisk_isEscaped

    /// "*" (0x2A) is NOT in the unreserved set and must be percent-encoded as "%2A".
    func test_RS5_goQueryEscape_asterisk_isEscaped() {
        let result = SecureEnclaveRequestSigner.goQueryEscape("*")
        XCTAssertEqual(result, "%2A", "asterisk must be percent-encoded as %2A")
    }

    // MARK: - buildSortedQuery_sortsByKeyBytewise

    /// Keys "b", "a", "z" must produce "a=1&b=2&z=3" (sorted bytewise by key).
    func test_RS6_buildSortedQuery_sortsByKeyBytewise() {
        let q = ["b": "2", "a": "1", "z": "3"]
        let result = SecureEnclaveRequestSigner.buildSortedQuery(q)
        XCTAssertEqual(result, "a=1&b=2&z=3",
                       "query parameters must be sorted bytewise by key")
    }

    // MARK: - buildSortedQuery_empty_returnsEmptyString

    func test_RS7_buildSortedQuery_empty_returnsEmptyString() {
        let result = SecureEnclaveRequestSigner.buildSortedQuery([:])
        XCTAssertEqual(result, "", "empty query map must produce empty string")
    }

    // MARK: - sha256Hex_emptyData_knownHash

    /// SHA-256 of zero bytes is the well-known constant.
    func test_RS8_sha256Hex_emptyData_knownHash() {
        let result = SecureEnclaveRequestSigner.sha256Hex(Data())
        XCTAssertEqual(
            result,
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            "SHA-256 of empty data must match the RFC-known hash"
        )
    }

    // MARK: - buildCanonical_has7Lines

    /// The canonical string must contain exactly 7 newline-separated fields.
    func test_RS9_buildCanonical_has7Lines() {
        let canonical = SecureEnclaveRequestSigner.buildCanonical(
            method:   "POST",
            path:     "/v1/notifications/track",
            query:    ["foo": "bar"],
            body:     Data("{}".utf8),
            ts:       1_700_000_000,
            nonce:    "test-nonce",
            deviceId: "device-abc"
        )
        let lines = canonical.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 7, "canonical string must have exactly 7 newline-delimited fields")
    }

    // MARK: - pathNotLowercased_inCanonical

    /// The path field in the canonical string must be verbatim (not lowercased).
    func test_RS10_pathNotLowercased_inCanonical() {
        let mixedPath = "/V1/EspressoNotifyDevices"
        let canonical = SecureEnclaveRequestSigner.buildCanonical(
            method:   "GET",
            path:     mixedPath,
            query:    [:],
            body:     nil,
            ts:       1_000,
            nonce:    "n",
            deviceId: "d"
        )
        let lines = canonical.components(separatedBy: "\n")
        // Line index 1 is the PATH field (0=METHOD, 1=PATH, 2=QUERY, 3=BODY_HASH, 4=TS, 5=NONCE, 6=DEVICE_ID)
        XCTAssertEqual(lines[1], mixedPath,
                       "path must appear verbatim (not lowercased) in the canonical string")
    }
}

// feature: security.request-signing
