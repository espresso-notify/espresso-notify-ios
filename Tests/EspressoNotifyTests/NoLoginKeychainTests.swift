// The unit tests must not touch the developer's login keychain.
//
// A test that reads or writes the system keychain raises an access prompt on macOS and
// blocks an unattended `swift test`. The rule: every test builds its keychain objects over
// the in-memory backend (`Support/InMemoryKeychainBackend.swift`). This guard reads the test
// sources and fails when a test constructs a keychain object, a device-info record or the
// runtime without naming a backend, or when it names the system backend anywhere except
// the one SecItem-behaviour test in KeychainStoreTests (unique service, removes its item).

import XCTest

final class NoLoginKeychainTests: XCTestCase {

    private struct Source { let name: String; let code: String }

    private func testSources() throws -> [Source] {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "NoLoginKeychainTests.swift" }
        return try files.map { url in
            let text = try String(contentsOf: url, encoding: .utf8)
            let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            return Source(name: url.lastPathComponent, code: code)
        }
    }

    /// The argument text of every call to `callee` (text between its parentheses).
    private func arguments(of callee: String, in code: String) -> [String] {
        var result: [String] = []
        var search = code.startIndex..<code.endIndex
        while let hit = code.range(of: callee + "(", range: search) {
            // Skip a longer identifier that merely ends with the callee name (e.g. a test
            // function called `testWritesToKeychainStore()`).
            if hit.lowerBound > code.startIndex {
                let before = code[code.index(before: hit.lowerBound)]
                if before.isLetter || before.isNumber || before == "_" {
                    search = hit.upperBound..<code.endIndex
                    continue
                }
            }
            var depth = 1
            var i = hit.upperBound
            while i < code.endIndex, depth > 0 {
                if code[i] == "(" { depth += 1 } else if code[i] == ")" { depth -= 1 }
                i = code.index(after: i)
            }
            result.append(String(code[hit.upperBound..<code.index(before: i)]))
            search = i..<code.endIndex
        }
        return result
    }

    func testEveryKeychainObjectNamesAnInMemoryBackend() throws {
        let sources = try testSources()
        XCTAssertGreaterThan(sources.count, 10, "the guard must actually read the test sources")
        var offenders: [String] = []
        for source in sources {
            for callee in ["KeychainStore", "DeviceInfoKeychain"] {
                for args in arguments(of: callee, in: source.code) where !args.contains("backend:") {
                    offenders.append("\(source.name): \(callee)(\(args))")
                }
            }
            for args in arguments(of: "EspressoNotify.initialize", in: source.code) where !args.contains("keychainBackend:") {
                offenders.append("\(source.name): EspressoNotify.initialize(\(args))")
            }
            for args in arguments(of: "EspressoRuntime", in: source.code) where !args.contains("keychainBackend:") {
                offenders.append("\(source.name): EspressoRuntime(\(args))")
            }
        }
        XCTAssertEqual(offenders, [],
                       "These calls would use the system keychain and can block `swift test`")
    }

    func testSystemBackendAppearsOnlyInTheSecItemBehaviourTest() throws {
        let sources = try testSources()
        let users = sources.filter { $0.code.contains("SystemKeychainBackend") }.map(\.name)
        XCTAssertEqual(users, ["KeychainStoreTests.swift"],
                       "Only KeychainStoreTests may name the system backend")
        let count = sources.first { $0.name == "KeychainStoreTests.swift" }!
            .code.components(separatedBy: "SystemKeychainBackend").count - 1
        XCTAssertEqual(count, 1, "Exactly one SecItem-behaviour test may use the system keychain")
    }
}
