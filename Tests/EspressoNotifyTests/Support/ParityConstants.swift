// The shared behaviour numbers of the SDKs.
//
// Read from the copy of the shared constants that lives in this tree (Fixtures/parity/constants.json,
// bundled by the test target's `.copy("Fixtures")` resource): the package is mirrored alone, so a test cannot
// read the repository root.

import Foundation
import XCTest

enum ParityConstants {

    static let sdk = "ios"

    private static var constants: [String: [String: Any]] {
        get throws {
            let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/parity/constants.json")
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            return try XCTUnwrap(root?["constants"] as? [String: [String: Any]], "constants.json needs a constants object")
        }
    }

    /// Every key that applies to this SDK.
    static func keys() throws -> [String] {
        try constants.filter { ($0.value["applies_to"] as? [String])?.contains(sdk) == true }.keys.sorted()
    }

    /// The value of `key` for iOS: its exception when it has one, else the shared value.
    static func effective(_ key: String) throws -> Any {
        let entry = try XCTUnwrap(constants[key], "unknown parity constant \(key)")
        let applies = try XCTUnwrap(entry["applies_to"] as? [String])
        guard applies.contains(sdk) else { throw NSError(domain: "ParityConstants", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(key) does not apply to \(sdk)"]) }
        if let exceptions = entry["exceptions"] as? [String: [String: Any]], let own = exceptions[sdk] {
            return try XCTUnwrap(own["value"])
        }
        return try XCTUnwrap(entry["value"])
    }

    static func int(_ key: String) throws -> Int {
        try XCTUnwrap(try effective(key) as? Int, "\(key) is not an integer")
    }

    static func double(_ key: String) throws -> Double {
        try XCTUnwrap((try effective(key) as? NSNumber)?.doubleValue, "\(key) is not a number")
    }

    /// `attestation.providers`: the provider names the server accepts on the attestation verify route (shared by every
    /// SDK, so it is read straight from the shared list).
    static func attestationProviders() throws -> [String] {
        let entry = try XCTUnwrap(constants["attestation.providers"], "constants.json needs attestation.providers")
        return try XCTUnwrap(entry["value"] as? [String])
    }

    /// `capabilities.keys`: the keys every SDK `capabilities()` report carries (it applies to no single SDK, so
    /// it is read straight from the shared list).
    static func capabilityKeys() throws -> [String] {
        let entry = try XCTUnwrap(constants["capabilities.keys"], "constants.json needs capabilities.keys")
        return try XCTUnwrap(entry["value"] as? [String])
    }

    /// `gesture_events`: body, button and dismiss event names.
    static func gestures() throws -> [String: String] {
        try XCTUnwrap(try effective("gesture_events") as? [String: String])
    }
}
