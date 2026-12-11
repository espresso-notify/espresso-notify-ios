// SecureEnclaveRequestSigner: ECDSA P-256 request signing.
//
// Key lifecycle:
//   - On real iOS device: stored in Secure Enclave (kSecAttrTokenIDSecureEnclave).
//   - On simulator / macOS: falls back to software EC key (identical API surface).
//   - Idempotent: SecItemCopyMatching first; create only when absent.
//   - No .userPresence ACL — must sign in background / NSE / offline.
//
// Canonical string (byte-exact with Go url.Values.Encode):
//   7 newline-joined fields: METHOD, PATH_VERBATIM, SORTED_QUERY, SHA256_HEX(body),
//   TS, NONCE, DEVICE_ID.
//
// DER → P1363 conversion is required because SecKeyCreateSignature returns DER-encoded
// signatures but the backend expects the raw 64-byte (r‖s) IEEE P1363 format.
//
// Exempt paths (signHeaders returns nil, no headers injected):
//   /v1/attest/*         — attestation handshake itself
//
// The register is signed: on the first run the key is made before the request, its public
// key travels in the body and the server checks that first register against it. When no signature
// can be made the register still goes, unsigned (`SigningTransportWrapper`); every other call fails closed.
//
// Shared with the Notification Service Extension: when an App Group
// is configured the key is created in that Keychain access group (`accessGroup`), so the extension
// process can sign its own `received` request with the same key. The extension never creates the
// key (`canCreateKey: false`): if the app has not enabled signing, there is no key and the extension
// sends the request unsigned.

import Foundation
import Security
import CryptoKit

// MARK: - SigningError

enum SigningError: Error, Sendable {
    case keyGenerationFailed(String)
    case publicKeyExportFailed(String)
    case canonicalEncodingFailed
    case signingFailed(String)
}

// MARK: - RequestSigning

/// What signs a request: the headers for (method, path, query, body), or `nil` for an exempt path
/// or when there is no key to sign with. A protocol so a test signs with a CryptoKit key instead
/// of the Keychain.
package protocol RequestSigning: Sendable {
    func signHeaders(
        method: String,
        path: String,
        query: [String: String],
        body: Data?
    ) throws -> (ts: Int64, nonce: String, sig: String, deviceId: String)?
}

/// What `register` needs from the signer: the public key to provision on the server. A protocol
/// so a test registers with a fake key instead of one in the Keychain.
protocol SigningKeyProviding: Sendable {
    /// The SPKI-DER base64 public key sent as `signing_public_key`.
    func getPublicKeyBase64() throws -> String
}

/// The `X-KM-*` headers the backend verifies. A namespace of its own,
/// not an extension of `URLRequest`: an extension of a Foundation type shows up in the public
/// API dump even when its members are `package`.
package enum SigningHeaders {
    package static func apply(
        _ headers: (ts: Int64, nonce: String, sig: String, deviceId: String),
        to request: inout URLRequest
    ) {
        request.setValue(headers.deviceId,    forHTTPHeaderField: "X-KM-Device-Id")
        request.setValue(String(headers.ts),  forHTTPHeaderField: "X-KM-Timestamp")
        request.setValue(headers.nonce,       forHTTPHeaderField: "X-KM-Nonce")
        request.setValue(headers.sig,         forHTTPHeaderField: "X-KM-Signature")
        request.setValue("ES256",             forHTTPHeaderField: "X-KM-Sig-Alg")
    }
}

// MARK: - SigningKeyStore

/// Where the private key is looked up and made, when it is not the Keychain: a test signs with the
/// real signer over a key that lives in memory only.
struct SigningKeyStore: Sendable {
    let find: @Sendable () -> SecKey?
    let create: @Sendable () throws -> SecKey
    /// Forgets the key (`removeKey()`); a test store that never drops its key leaves it out.
    var remove: @Sendable () -> Void = {}
}

// MARK: - SigningKeyPresence

/// What a look for the signing key found. `unknown` is a Keychain that did not answer (a phone not unlocked since it
/// started, for example): it is not a reason to believe the key is gone.
enum SigningKeyPresence: Sendable, Equatable {
    case present
    case absent
    case unknown
}

// MARK: - SecureEnclaveRequestSigner

/// Signs outgoing requests with an ECDSA P-256 private key stored in the Secure Enclave
/// (or a software key on simulator / macOS for test builds).
///
/// `@unchecked Sendable`: all mutable state is the Keychain entry behind `keychainTag`;
/// SecItem* APIs are documented thread-safe. `deviceId` is behind a lock (it changes only at a confirmed erase).
final class SecureEnclaveRequestSigner: RequestSigning, SigningKeyProviding, @unchecked Sendable {

    // MARK: - Stored properties

    private let keychainTag: Data
    /// Keychain access group the key lives in (the App Group id when one is configured), so the
    /// Notification Service Extension can reach it. `nil`: the app's default group.
    private let accessGroup: String?
    /// `false` in the extension: it signs with the key the app created and never makes its own.
    private let canCreateKey: Bool
    /// `nil`: the Keychain.
    private let keyStore: SigningKeyStore?
    /// Stable device identifier cached at init time (from DeviceInfo).
    /// An earlier design passed EspressoStore, but actor-isolated async reads
    /// are incompatible with the synchronous signing path. deviceId is provided
    /// directly from DeviceInfo instead (same source of truth, synchronous).
    /// It changes only when the server confirmed the erase of the device (`startNewDevice(id:)`).
    private let currentDeviceId: LockedValue<String>
    var deviceId: String { currentDeviceId.withLock { $0 } }   // internal for tests

    // MARK: - SPKI DER header for P-256 (AlgorithmIdentifier + BIT STRING wrapper)

    /// ASN.1 SubjectPublicKeyInfo prefix for P-256 (prime256v1).
    /// Prepend to the raw 65-byte uncompressed point (04 || x || y) from SecKeyCopyExternalRepresentation
    /// to produce a DER-encoded SPKI blob suitable for base64 encoding and sending to the server.
    static let p256SpkiHeader = Data([
        0x30, 0x59,  // SEQUENCE, length 89
        0x30, 0x13,  // SEQUENCE, length 19 (AlgorithmIdentifier)
        0x06, 0x07,  // OID, length 7  (ecPublicKey 1.2.840.10045.2.1)
        0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08,  // OID, length 8  (prime256v1 1.2.840.10045.3.1.7)
        0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07,
        0x03, 0x42, 0x00  // BIT STRING, length 66, 0 unused bits
    ])

    // MARK: - Init

    /// - Parameters:
    ///   - keychainTag: Application tag used to store/retrieve the private key. Defaults to
    ///                  "com.espresso.signing.key" encoded as UTF-8 Data.
    ///   - deviceId:    Stable non-PII device identifier (IDFV-derived UUID from DeviceInfo).
    ///                  Included verbatim in the canonical string and X-KM-Device-Id header.
    ///   - accessGroup: Keychain access group for the key (the App Group id), so the Notification
    ///                  Service Extension can sign with it. `nil` keeps the key private to the app.
    ///   - canCreateKey: `false` for the extension: `signHeaders` then returns `nil` when the app
    ///                  has not created the key yet, instead of creating one the app cannot see.
    ///   - keyStore: Replaces the Keychain (tests).
    init(
        keychainTag: Data = "com.espresso.signing.key".data(using: .utf8)!,
        deviceId: String = "",
        accessGroup: String? = nil,
        canCreateKey: Bool = true,
        keyStore: SigningKeyStore? = nil
    ) {
        self.keychainTag  = keychainTag
        self.currentDeviceId = LockedValue(deviceId)
        self.accessGroup  = accessGroup
        self.canCreateKey = canCreateKey
        self.keyStore     = keyStore
    }

    // MARK: - Key management

    /// Idempotently retrieve or create the private key.
    ///
    /// On a real iOS device the key lives in the Secure Enclave.
    /// On simulator or macOS builds the key is a software EC key in the regular Keychain.
    func ensureKey() throws -> SecKey {
        if let existing = findExistingKey() {
            return existing
        }
        guard canCreateKey else { throw SigningError.keyGenerationFailed("no signing key to use") }
        return try createKey()
    }

    /// Delete the signing key (Secure Enclave or software), so the next `ensureKey()` makes a new one.
    ///
    /// Called when the server confirmed the erase of the device: the server deleted the public key it
    /// held for the device id, and a new device starts with a key of its own.
    func removeKey() {
        if let keyStore {
            keyStore.remove()
            return
        }
        var query: [String: Any] = [
            kSecClass as String:              kSecClassKey,
            kSecAttrApplicationTag as String: keychainTag,
            kSecAttrKeyClass as String:       kSecAttrKeyClassPrivate,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        SecItemDelete(query as CFDictionary)
    }

    /// Delete the key and sign with `id` from now on: the device of a confirmed erase is a new device.
    func startNewDevice(id: String) {
        removeKey()
        currentDeviceId.withLock { $0 = id }
    }

    /// Export the SPKI-DER base64 public key for inclusion in the register request body
    /// (`signing_public_key` field — see EspressoNotifyDevices.register).
    func getPublicKeyBase64() throws -> String {
        let privateKey = try ensureKey()
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw SigningError.publicKeyExportFailed("SecKeyCopyPublicKey returned nil")
        }
        var exportError: Unmanaged<CFError>?
        guard let rawData = SecKeyCopyExternalRepresentation(publicKey, &exportError) as Data? else {
            let msg = exportError?.takeRetainedValue().localizedDescription ?? "unknown"
            throw SigningError.publicKeyExportFailed(msg)
        }
        // rawData is the 65-byte uncompressed EC point (04 || x || y).
        let spki = Self.p256SpkiHeader + rawData
        return spki.base64EncodedString()
    }

    // MARK: - Request signing

    /// Sign an outgoing request and return the X-KM-* header values, or nil for exempt paths.
    ///
    /// Exempt paths (returns nil — no headers injected):
    /// - `/v1/attest/*`         — attestation handshake itself
    ///
    /// - Parameters:
    ///   - method:  HTTP verb (e.g. "POST"), used verbatim in canonical string.
    ///   - path:    Request path (e.g. "/v1/devices/identify"), NOT lowercased.
    ///   - query:   Query parameters (sorted byte-wise by key in canonical string).
    ///   - body:    Raw request body bytes; nil treated as empty (SHA-256 of empty = e3b0…).
    /// - Returns:  Tuple of (ts, nonce, sig, deviceId) or nil for exempt paths.
    /// - Throws:   `SigningError` if key creation or signing fails.
    func signHeaders(
        method: String,
        path: String,
        query: [String: String],
        body: Data?
    ) throws -> (ts: Int64, nonce: String, sig: String, deviceId: String)? {
        // Exempt paths — return nil (no headers added)
        if path.hasPrefix("/v1/attest/") {
            return nil
        }

        // The extension never makes a key: without the app's key it sends the request unsigned.
        if !canCreateKey && findExistingKey() == nil { return nil }

        let ts    = Int64(Date().timeIntervalSince1970)
        let nonce = UUID().uuidString
        let deviceId = self.deviceId   // read once: the canonical string and the header carry the same id

        let canonical     = Self.buildCanonical(
            method: method, path: path, query: query,
            body: body, ts: ts, nonce: nonce, deviceId: deviceId
        )
        guard let canonicalData = canonical.data(using: .utf8) else {
            throw SigningError.canonicalEncodingFailed
        }

        let privateKey = try ensureKey()
        var sigError: Unmanaged<CFError>?
        // .ecdsaSignatureMessageX962SHA256: the framework hashes canonicalData internally.
        // Do NOT pre-hash; passing pre-hashed data would double-hash.
        guard let derSig = SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            canonicalData as CFData,
            &sigError
        ) as Data? else {
            let msg = sigError?.takeRetainedValue().localizedDescription ?? "unknown"
            throw SigningError.signingFailed(msg)
        }

        // Convert DER → raw P1363 (64 bytes: r‖s each zero-left-padded to 32 bytes)
        let p1363 = Self.derToP1363(derSig)
        return (ts: ts, nonce: nonce, sig: p1363.base64EncodedString(), deviceId: deviceId)
    }

    // MARK: - Helpers (internal for unit-test access via @testable import)

    /// Convert a DER-encoded ECDSA signature to the raw IEEE P1363 format (r‖s, each n bytes).
    ///
    /// DER structure: SEQUENCE { INTEGER r, INTEGER s }
    /// DER INTEGERs are sign-extended: a leading 0x00 byte may be present when the MSB is set.
    /// P1363 requires fixed-width (n=32 for P-256) unsigned big-endian integers.
    ///
    /// - Parameters:
    ///   - der: DER-encoded ECDSA signature (typically 70–72 bytes for P-256).
    ///   - n:   Output component width in bytes. Default 32 (P-256).
    /// - Returns: 2n-byte P1363 signature (r‖s).
    static func derToP1363(_ der: Data, n: Int = 32) -> Data {
        // Skip SEQUENCE tag (der[0] = 0x30) and length field.
        var i = 2
        // Handle long-form DER length encoding (length > 127 bytes).
        if der[1] & 0x80 != 0 { i += Int(der[1] & 0x7F) }
        // Parse r: der[i]=0x02 (INTEGER tag), der[i+1]=rLen, der[i+2...] = r bytes
        let rLen = Int(der[i + 1])
        let r    = der.subdata(in: (i + 2)..<(i + 2 + rLen))
        // Parse s immediately after r.
        let j    = i + 2 + rLen
        let sLen = Int(der[j + 1])
        let s    = der.subdata(in: (j + 2)..<(j + 2 + sLen))
        // Strip leading zero bytes (DER sign-extension), then left-pad to n bytes.
        func fix(_ b: Data) -> Data {
            var x = b
            while x.first == 0 { x = x.dropFirst() }
            return Data(repeating: 0, count: max(0, n - x.count)) + x
        }
        return fix(r) + fix(s)
    }

    /// Percent-encode a string using Go's `url.QueryEscape` rules (byte-exact parity).
    ///
    /// Rules:
    /// - Unreserved (A-Z a-z 0-9 - _ . ~): copy verbatim.
    /// - Space (0x20): encode as "+".
    /// - Everything else: encode each UTF-8 byte as %XX (uppercase hex).
    static func goQueryEscape(_ s: String) -> String {
        var out = ""
        for byte in s.utf8 {
            switch byte {
            case 0x41...0x5A,   // A-Z
                 0x61...0x7A,   // a-z
                 0x30...0x39,   // 0-9
                 0x2D,          // -
                 0x5F,          // _
                 0x2E,          // .
                 0x7E:          // ~
                out.append(Character(UnicodeScalar(byte)))
            case 0x20:          // space → +
                out += "+"
            default:
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    /// Build the sorted, percent-encoded query string (byte-exact with Go url.Values.Encode).
    ///
    /// - Keys sorted by UTF-8 byte order.
    /// - Each key/value pair percent-encoded with `goQueryEscape`.
    /// - Pairs joined with "&".
    /// - Empty map → "".
    static func buildSortedQuery(_ q: [String: String]) -> String {
        guard !q.isEmpty else { return "" }
        return q
            .sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
            .map { "\(goQueryEscape($0.key))=\(goQueryEscape($0.value))" }
            .joined(separator: "&")
    }

    /// SHA-256 of `data`, hex-encoded lowercase.
    /// Empty input → "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855".
    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Assemble the 7-line canonical string signed by ECDSA.
    ///
    /// Line order: METHOD, PATH, SORTED_QUERY, SHA256_HEX(body), TS, NONCE, DEVICE_ID
    /// PATH is never lowercased (byte-verbatim from the caller).
    static func buildCanonical(
        method: String,
        path: String,
        query: [String: String],
        body: Data?,
        ts: Int64,
        nonce: String,
        deviceId: String
    ) -> String {
        let bodyHash    = sha256Hex(body ?? Data())
        let sortedQuery = buildSortedQuery(query)
        return [method, path, sortedQuery, bodyHash, String(ts), nonce, deviceId]
            .joined(separator: "\n")
    }

    // MARK: - Private key helpers

    private func findExistingKey() -> SecKey? {
        lookUpKey().key
    }

    /// Looks the key up and says what the Keychain answered: only `errSecItemNotFound` means there is no key.
    private func lookUpKey() -> (key: SecKey?, presence: SigningKeyPresence) {
        if let keyStore {
            let key = keyStore.find()
            return (key, key == nil ? .absent : .present)
        }
        var query: [String: Any] = [
            kSecClass as String:              kSecClassKey,
            kSecAttrApplicationTag as String: keychainTag,
            kSecAttrKeyClass as String:       kSecAttrKeyClassPrivate,
            kSecReturnRef as String:          true,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        // Limit to one result so we don't accidentally return multiple keys.
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return (nil, .absent) }
        guard status == errSecSuccess, let key = result else { return (nil, .unknown) }
        // swiftlint:disable:next force_cast
        return ((key as! SecKey), .present)
    }

    /// Whether this device holds its signing key, without making one. The reinstall rule of `DeviceInfo` reads it
    /// before the first register: a device id that has no key can never sign.
    func keyPresence() -> SigningKeyPresence {
        lookUpKey().presence
    }

    private func createKey() throws -> SecKey {
        if let keyStore { return try keyStore.create() }
        #if targetEnvironment(simulator) || os(macOS)
        return try createSoftwareKey()
        #else
        return try createSecureEnclaveKey()
        #endif
    }

    private func createSecureEnclaveKey() throws -> SecKey {
        var acError: Unmanaged<CFError>?
        guard let acl = SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            [.privateKeyUsage],
            &acError
        ), acError == nil else {
            let msg = acError?.takeRetainedValue().localizedDescription ?? "unknown"
            throw SigningError.keyGenerationFailed("ACL creation failed: \(msg)")
        }

        let privateKeyAttrs: [String: Any] = [
            kSecAttrIsPermanent as String:    true,
            kSecAttrApplicationTag as String: keychainTag,
            kSecAttrAccessControl as String:  acl,
        ]
        var attrsGroup: [String: Any] = privateKeyAttrs
        if let accessGroup { attrsGroup[kSecAttrAccessGroup as String] = accessGroup }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String:       kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String:       kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String:   attrsGroup,
        ]
        var keyError: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &keyError) else {
            let msg = keyError?.takeRetainedValue().localizedDescription ?? "unknown"
            throw SigningError.keyGenerationFailed("SecKeyCreateRandomKey (SE) failed: \(msg)")
        }
        return key
    }

    private func createSoftwareKey() throws -> SecKey {
        let privateKeyAttrs: [String: Any] = [
            kSecAttrIsPermanent as String:    true,
            kSecAttrApplicationTag as String: keychainTag,
            kSecAttrAccessible as String:     kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var attrsGroup: [String: Any] = privateKeyAttrs
        if let accessGroup { attrsGroup[kSecAttrAccessGroup as String] = accessGroup }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String:       kSecAttrKeyTypeEC,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String:   attrsGroup,
        ]
        var keyError: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &keyError) else {
            let msg = keyError?.takeRetainedValue().localizedDescription ?? "unknown"
            throw SigningError.keyGenerationFailed("SecKeyCreateRandomKey (SW) failed: \(msg)")
        }
        return key
    }
}
