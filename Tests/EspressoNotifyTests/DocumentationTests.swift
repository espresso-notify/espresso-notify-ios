// The README, the CHANGELOG and the DocC articles describe the API that exists
// and say what is true about the release.
//
//   - every public symbol has a documentation comment (scripts/check-public-docs.py)
//   - every EspressoNotify.<name> the documents mention is in the locked API baseline
//   - every <doc:Article> link of the DocC catalog has an article, every article is linked, and the stale
//     articles of an API that never existed are gone
//   - what the release promises is written down: 0.1.0 is released, pinning is opt-in with no default
//     pins, the App Attest entitlement, the extension and the App Group
//   - example data only: no live key, no company name of the past, no internal version name

import XCTest

final class DocumentationTests: XCTestCase {

    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
    private var catalog: URL { root.appendingPathComponent("Sources/EspressoNotify/EspressoNotify.docc") }

    private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    private func articles() throws -> [String: String] {
        var result: [String: String] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: catalog.path) where name.hasSuffix(".md") {
            result[String(name.dropLast(3))] = try text(catalog.appendingPathComponent(name))
        }
        return result
    }

    private func everyDocument() throws -> [String: String] {
        var all = try articles().reduce(into: [String: String]()) { $0["docc/\($1.key).md"] = $1.value }
        all["README.md"] = try text(root.appendingPathComponent("README.md"))
        all["CHANGELOG.md"] = try text(root.appendingPathComponent("CHANGELOG.md"))
        return all
    }

    private func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", root.appendingPathComponent("scripts/check-public-docs.py").path] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }


    func testDT1_everyPublicSymbolIsDocumented() throws {
        let result = try run([])
        XCTAssertEqual(result.status, 0, result.output)
    }

    func testDT1b_theCheckFindsWhatIsMissing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_docs_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        try """
        /// Documented.
        public struct Documented {
            /// Documented property.
            public let a: Int
            public let b: Int
            public init(a: Int, b: Int) { self.a = a; self.b = b }
            /// Documented.
            @discardableResult
            public func go() -> Int { a }
            public func undocumented() {}
        }
        public enum Mode {
            /// Documented case.
            case on
            case off
        }
        enum Hidden {
            case x
            func y() {}
        }
        """.write(to: dir.appendingPathComponent("Code.swift"), atomically: true, encoding: .utf8)

        let result = try run(["--sources", dir.path])
        XCTAssertEqual(result.status, 1)
        for missing in ["public let b: Int", "public init(a: Int, b: Int)", "public func undocumented()", "case off"] {
            XCTAssertTrue(result.output.contains(missing), "should report: \(missing)\n\(result.output)")
        }
        for fine in ["public struct Documented", "public let a: Int", "public func go()", "case on", "case x"] {
            XCTAssertFalse(result.output.contains("without documentation: \(fine)"), "should not report: \(fine)\n\(result.output)")
        }
    }


    private func apiNames() throws -> Set<String> {
        let data = try Data(contentsOf: root.appendingPathComponent("api/EspressoNotify.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let nodes = try XCTUnwrap((json["ABIRoot"] as? [String: Any])?["children"] as? [[String: Any]])
        let entry = try XCTUnwrap(nodes.first { $0["kind"] as? String == "TypeDecl" && $0["name"] as? String == "EspressoNotify" })
        return Set((entry["children"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
    }

    func testDT2_everyEspressoNotifyCallInTheDocumentsExists() throws {
        let names = try apiNames()
        XCTAssertTrue(names.contains("initialize"))
        let pattern = try NSRegularExpression(pattern: #"EspressoNotify\.([a-zA-Z]+)"#)
        var unknown: [String] = []
        for (file, body) in try everyDocument() {
            for match in pattern.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                let name = String(body[Range(match.range(at: 1), in: body)!])
                // Not members of the entry point: the app's own type names in prose, nested types, the module.
                if ["Preference", "QueueStats", "Attestation", "docc"].contains(name) { continue }   // nested types; the folder EspressoNotify.docc
                if !names.contains(name) { unknown.append("\(file): EspressoNotify.\(name)") }
            }
        }
        XCTAssertEqual(unknown, [], "the documents name calls that do not exist")
    }


    func testDT3_theCatalogIsConsistent() throws {
        let all = try articles()
        let landing = try XCTUnwrap(all["EspressoNotify"])
        let linked = Set(try NSRegularExpression(pattern: #"<doc:([A-Za-z]+)>"#)
            .matches(in: landing, range: NSRange(landing.startIndex..., in: landing))
            .map { String(landing[Range($0.range(at: 1), in: landing)!]) })
        let articleNames = Set(all.keys).subtracting(["EspressoNotify"])
        XCTAssertEqual(linked, articleNames, "every article is linked from the landing page and every link has an article")
        for required in ["GettingStarted", "ServiceExtension", "AppGroup", "Firebase", "Identity", "Attestation", "DeepLinks"] {
            XCTAssertTrue(articleNames.contains(required), "missing article \(required)")
        }
        // The old articles described calls that never existed.
        for stale in ["optOut()", "optIn()", "projectKey:", "initialize(config:", "DELETE /api/v1/devices"] {
            for (file, body) in try everyDocument() { XCTAssertFalse(body.contains(stale), "\(file) still mentions \(stale)") }
        }
    }


    func testDT4_whatTheOwnerDecidedIsWrittenDown() throws {
        let readme = try text(root.appendingPathComponent("README.md"))
        XCTAssertTrue(readme.contains(".upToNextMajor(from: \"0.1.0\")"))
        XCTAssertNil(readme.range(of: "0.1.0 is not released"))
        XCTAssertTrue(readme.contains("no pin ships with the SDK"), "no default pins")
        XCTAssertTrue(readme.contains("opt-in"))
        XCTAssertTrue(readme.contains("certificate authority"), "why there is no default pin")
        XCTAssertTrue(readme.contains("com.apple.developer.devicecheck.appattest-environment"))
        XCTAssertTrue(readme.contains("EspressoAppGroupId"))
        XCTAssertTrue(readme.contains("ENTERPRISE"))

        let changelog = try text(root.appendingPathComponent("CHANGELOG.md"))
        XCTAssertTrue(changelog.contains("## [Unreleased]"))
        XCTAssertTrue(changelog.contains("## [0.1.0] - 2026-12-11"))
        XCTAssertTrue(changelog.contains("### Added") && changelog.contains("### Security"))

        let all = try articles()
        XCTAssertTrue(try XCTUnwrap(all["Attestation"]).contains("com.apple.developer.devicecheck.appattest-environment"))
        XCTAssertTrue(try XCTUnwrap(all["Pinning"]).contains("No pin ships with the SDK"))
        XCTAssertNil(try XCTUnwrap(all["EspressoNotify"]).range(of: "not released yet"))
        XCTAssertTrue(try XCTUnwrap(all["ServiceExtension"]).contains("EspressoAppGroupId"))
    }


    /// The old company name, put together here so this file does not spell it (a search of the
    /// SDK trees for the name must find nothing, this test included).
    private static let oldCompanyName = ["caf", "feee"].joined()

    func testDT5_exampleDataOnly() throws {
        for (file, body) in try everyDocument() {
            XCTAssertNil(body.range(of: "pk_live_"), "\(file): a live key")
            XCTAssertNil(body.range(of: "pk_test_"), "\(file): a test key")
            XCTAssertNil(body.range(of: Self.oldCompanyName, options: .caseInsensitive), "\(file): the old company name")
            XCTAssertNil(body.range(of: #"\b[A-Z0-9]{10}\.com\."#, options: .regularExpression), "\(file): a team id")
            for internalName in ["setup-wizard", "fase 2", "phase 2", "v2 "] {
                XCTAssertNil(body.range(of: internalName, options: .caseInsensitive), "\(file): internal name \(internalName)")
            }
            // Ticket and decision ids are upper case ("sdk-ios-fcm" is a folder, not one).
            for ticket in ["IOS-", "AD-2", "NSDK-"] {
                XCTAssertNil(body.range(of: ticket), "\(file): internal id \(ticket)")
            }
            // Bundle ids and groups are examples under com.example.
            let ids = try NSRegularExpression(pattern: #"\b(?:group|com)\.[a-z0-9]+\.[a-z0-9.]+"#)
            for match in ids.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                let id = String(body[Range(match.range, in: body)!])
                let allowed = ["com.example.", "group.com.example.", "com.apple.", "com.espressonotify."]
                XCTAssertTrue(allowed.contains { id.hasPrefix($0) }, "\(file): \(id) is not an example id")
            }
        }
    }
}
