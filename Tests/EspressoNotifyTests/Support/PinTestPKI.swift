// A test PKI for the pinning tests: three certificates made with openssl, and a SecTrust over them.
//
//   "Pin Test Root"         EC P-256   self-signed, valid until 2054
//   "Pin Test Intermediate" EC P-384   signed by the root, valid until 2051
//   "api.pintest.example"   RSA-3072   signed by the intermediate, valid until 2048
//
// The three key types and sizes are on purpose: the old leaf-only code knew P-256, RSA-2048 and
// RSA-4096 and gave a wrong hash for the others. The expected pins were printed by openssl from the
// certificates, not computed by the code under test:
//
//   openssl x509 -in cert.pem -pubkey -noout | openssl pkey -pubin -outform der \
//     | openssl dgst -sha256 -binary | openssl base64

import XCTest
import Security
@testable import EspressoNotify

enum PinTestPKI {
    static let rootPin  = "Nu7tD1qjP+ZJgKJrjVkgApnaX9Cd0Y7E0bTq6VzgGHo="    // EC P-256
    static let interPin = "xxbBs9xHNOgZT9eSsEUZVAglN3QIOW69mUWFuJtpFiU="    // EC P-384
    static let leafPin  = "+doehUaGp+X+GnPg512bu81TwhUqyEmf0E5J6OdBN3Q="    // RSA-3072
    /// The hash of an EC key that is in none of the certificates.
    static let strangerPin = "6EXbCbPUOt1wW0Xlj2vrFdLtgn2XHpzz6kXxN4nMwzY="

    static let rootB64 =
        "MIIBazCCARGgAwIBAgIJAOfZJ1N8+byOMAoGCCqGSM49BAMCMBgxFjAUBgNVBAMMDVBpbiBUZXN0IFJvb3QwIBcNMjYxMDI3MDAx" +
        "MDUxWhgPMjA1NDAzMTQwMDEwNTFaMBgxFjAUBgNVBAMMDVBpbiBUZXN0IFJvb3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQq" +
        "tkqwQa0oBZbmJe2YxiydMsGtr1gEsZO5LmOH/AOb/ey2rIufIn5EFQyaPt/Wbq8huRrz3HIcEiJ3f1ZtidzUo0IwQDAPBgNVHRMB" +
        "Af8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjAdBgNVHQ4EFgQU/hwyMnT1TGtc6yuimM6wOF71y6EwCgYIKoZIzj0EAwIDSAAwRQIg" +
        "cPWkKeArhWUbWp0IQaQ3FenH7UYsv6p2CEl7nKVsJE0CIQCzjemtrRjsOjoJu2ICPTTJPMn3rUx0seiM79mBPfHTOw=="
    static let interB64 =
        "MIIBlDCCATmgAwIBAgIJAKfmrhsfQh6LMAoGCCqGSM49BAMCMBgxFjAUBgNVBAMMDVBpbiBUZXN0IFJvb3QwIBcNMjYxMDI3MDAx" +
        "MDUxWhgPMjA1MTA2MTgwMDEwNTFaMCAxHjAcBgNVBAMMFVBpbiBUZXN0IEludGVybWVkaWF0ZTB2MBAGByqGSM49AgEGBSuBBAAi" +
        "A2IABHgqoTeuWRDF8ImZ7pX1C1aXbyDm+IdhzrtCQyiX15P3lyEgAmheopXafENTbBbW1K/oqEZj4n8uAAe17Hb7a9SkS4n6cCIw" +
        "HjDJHeRvROlJpD0bXtU9UKcHqpxnY6x6mqNFMEMwEgYDVR0TAQH/BAgwBgEB/wIBADAOBgNVHQ8BAf8EBAMCAQYwHQYDVR0OBBYE" +
        "FDos/Oa01k3TW4nChaWUI+0kr/9NMAoGCCqGSM49BAMCA0kAMEYCIQCvOwTYY6aeA94LSt+DOYkZKavGBko1L5teuvCnOGD5JgIh" +
        "AJ5oQUD1bA1b0OTFPjfSaOJVMpaUCFoWUjRvhE8EeOKU"
    static let leafB64 =
        "MIIC9TCCAnugAwIBAgIJAOIX6xcHC8dMMAoGCCqGSM49BAMCMCAxHjAcBgNVBAMMFVBpbiBUZXN0IEludGVybWVkaWF0ZTAeFw0y" +
        "NjEwMjcwMDEwNTFaFw00ODA5MjEwMDEwNTFaMB4xHDAaBgNVBAMME2FwaS5waW50ZXN0LmV4YW1wbGUwggGiMA0GCSqGSIb3DQEB" +
        "AQUAA4IBjwAwggGKAoIBgQCkK2d1dRnjLEqSjdqSJjZMOUJ0JqMWBBQDIB6HILQHLEmib5Dfk9oz0nj7U1AzD5marGj17A5wu5mT" +
        "QeidIHimHV4F4VGnKZGSjpfZjBJtAh3whaoAeQREJ/XUSy20giKblSyeTRbMqZQ2TRyJdrralAULR0dIrzkz+P9A4XPWbQBQIei7" +
        "61pl5rvx44Mv2QRofccnqRneRaACN6vbymr7QGFFy9IdeZSQPtq64m+RTB8g2q3gP4jVLQN06Iko3eQjaZOkWWdsbZU6AcxYH1Vi" +
        "GJmUByAUybWe89W0gaDDplbCP32AZwCcoyaNdlVuAxh5aMk36t3BAThAKeEGyPm/LNU1lumMCtPYGuDklKsFl0JaRLEOASg4C996" +
        "EpH6J2LhzOSeGhiq7xguIZXLCIegUKhClb79tyF1SMXhlPIcHmelGq+GS6SWa22rOv00rQtF/Y+0C/Ifo5mGLPtciPnOyp1yry64" +
        "a/Z2QVWZzr1mZuUjrVjPTiTwUqh8U4Z6cxUCAwEAAaNVMFMwDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCBaAwEwYDVR0lBAww" +
        "CgYIKwYBBQUHAwEwHgYDVR0RBBcwFYITYXBpLnBpbnRlc3QuZXhhbXBsZTAKBggqhkjOPQQDAgNoADBlAjB30xR4shlu+M4JMi7G" +
        "VxuzHIaLceAIknr6E7zg4phVPCIejtPDZhm3cH4c+7tKu44CMQDzSS2tMJAia/aIJaBjip7aYAg/ccnIk3pTspu1hYmuCpsehHH9" +
        "TECBe3A7Vb8WXis="

    static func der(_ base64: String) -> Data { Data(base64Encoded: base64)! }
    static var root: Data { der(rootB64) }
    static var inter: Data { der(interB64) }
    static var leaf: Data { der(leafB64) }

    /// A trust over leaf and intermediate that trusts only the test root, checked in 2030.
    static func trust(anchors: [Data]? = nil, verifyAt: Date = Date(timeIntervalSince1970: 1_893_456_000)) -> SecTrust {
        let certificates = [leaf, inter].map { SecCertificateCreateWithData(nil, $0 as CFData)! }
        var trust: SecTrust?
        precondition(SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess)
        let anchorCertificates = (anchors ?? [root]).map { SecCertificateCreateWithData(nil, $0 as CFData)! }
        SecTrustSetAnchorCertificates(trust!, anchorCertificates as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust!, true)
        SecTrustSetVerifyDate(trust!, verifyAt as CFDate)
        return trust!
    }
}
