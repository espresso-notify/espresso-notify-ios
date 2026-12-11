// The shared project key rule, driven by the copy of the shared fixture `key-validation.json` that lives
// in this tree (Fixtures/parity/key-validation.json). Every row is read; no key is typed here.
//
//   - every row: refuse throws, warn does not throw and logs one warning, accept neither throws nor warns
//   - the error for a secret key says the key belongs on the server and where to copy the public key
//
// feature: registration.initialize

import XCTest
@testable import EspressoNotify

final class KeyValidationTests: XCTestCase {

    private final class Captured: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(EspressoNotifyLogLevel, String)] = []
        func add(_ level: EspressoNotifyLogLevel, _ text: String) { lock.lock(); items.append((level, text)); lock.unlock() }
        var all: [(EspressoNotifyLogLevel, String)] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private var captured: Captured!

    override func setUp() {
        super.setUp()
        captured = Captured()
        let target = captured!
        EspressoLog.sink = { level, text in target.add(level, text) }
    }

    override func tearDown() {
        EspressoLog.sink = nil
        super.tearDown()
    }

    private struct Row { let key: String; let outcome: String }

    private func rows() throws -> [Row] {
        let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/parity/key-validation.json")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let list = try XCTUnwrap(root?["rows"] as? [[String: String]], "key-validation.json needs a rows list")
        return list.map { Row(key: $0["key"] ?? "", outcome: $0["outcome"] ?? "") }
    }

    func testKV1_everyRowOfTheFixture() throws {
        let all = try rows()
        XCTAssertEqual(Set(all.map { $0.outcome }), ["accept", "warn", "refuse"])
        for row in all {
            let before = captured.all.count
            switch row.outcome {
            case "refuse":
                XCTAssertThrowsError(try EspressoTransport.validated(projectId: row.key), "refuse: \(row.key)") { error in
                    guard case EspressoNotifyError.invalidProjectId = error else {
                        return XCTFail("Expected invalidProjectId for \(row.key), got \(error)")
                    }
                }
            case "warn":
                XCTAssertNoThrow(try EspressoTransport.validated(projectId: row.key), "warn: \(row.key)")
                XCTAssertEqual(captured.all.count - before, 1, "warn: one warning for \(row.key)")
                XCTAssertEqual(captured.all.last?.0, .warn)
            case "accept":
                XCTAssertNoThrow(try EspressoTransport.validated(projectId: row.key), "accept: \(row.key)")
                XCTAssertEqual(captured.all.count - before, 0, "accept: no warning for \(row.key)")
            default:
                XCTFail("unknown outcome \(row.outcome)")
            }
        }
    }

    func testKV2_theSecretKeyErrorSaysWhereTheKeyBelongsAndWhereToCopyTheOtherOne() throws {
        let secret = try XCTUnwrap(try rows().first { $0.outcome == "refuse" && $0.key.hasPrefix("sk_live_") }).key
        XCTAssertThrowsError(try EspressoTransport.validated(projectId: secret)) { error in
            guard case EspressoNotifyError.invalidProjectId(let msg) = error else {
                return XCTFail("Expected invalidProjectId, got \(error)")
            }
            XCTAssertTrue(msg.contains("pk_"), msg)
            XCTAssertTrue(msg.contains("server"), msg)
            XCTAssertTrue(msg.contains("dashboard, under your project, API keys"), msg)
            XCTAssertFalse(msg.contains(secret), "the message never echoes the key")
        }
    }
}
