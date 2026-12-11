// Loader for the contract fixtures generated from the backend.
//
// Files live in Tests/EspressoNotifyTests/Fixtures/contract (written by
// `go test ./internal/contract/nativesdk -run TestNativeContract -update`). A test that touches
// the wire reads these files; it never carries a hand-written stub of a backend answer.

import Foundation
import XCTest

enum ContractFixtures {

    private static var directory: URL {
        Bundle.module.resourceURL!.appendingPathComponent("Fixtures/contract")
    }

    /// Names (with extension) of the fixtures that start with `prefix`, sorted.
    static func names(withPrefix prefix: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }
            .sorted()
    }

    /// The raw bytes of one fixture.
    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(name))
    }

    /// One fixture parsed as a JSON object.
    static func object(_ name: String) throws -> [String: Any] {
        let value = try JSONSerialization.jsonObject(with: data(name))
        return try XCTUnwrap(value as? [String: Any], "\(name) must be a JSON object")
    }

    /// The `body` of a response fixture (`register_response.json`, ...): what the backend sends.
    static func body(_ name: String) throws -> Data {
        let root = try object(name)
        let body = try XCTUnwrap(root["body"], "\(name) needs a body")
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// An `error_*.json` fixture: the answer the backend sends for a failure.
    struct ErrorAnswer {
        let name: String
        let status: Int
        /// The body exactly as the backend serializes it.
        let body: Data
        let bodyObject: [String: Any]
        /// Response headers, for example `Retry-After`.
        let headers: [String: String]
    }

    static func errorAnswer(_ name: String) throws -> ErrorAnswer {
        let root = try object(name)
        let status = try XCTUnwrap(root["status"] as? Int, "\(name) needs a status")
        let bodyObject = try XCTUnwrap(root["body"] as? [String: Any], "\(name) needs a body")
        let body = try JSONSerialization.data(withJSONObject: bodyObject)
        return ErrorAnswer(name: name, status: status, body: body, bodyObject: bodyObject,
                           headers: (root["headers"] as? [String: String]) ?? [:])
    }

    /// Serve `answer` from the shared `StubURLProtocol`.
    static func serve(_ answer: ErrorAnswer) {
        StubURLProtocol.stubbedStatusCode = answer.status
        StubURLProtocol.stubbedData = answer.body
        StubURLProtocol.stubbedHeaders = answer.headers
    }
}
