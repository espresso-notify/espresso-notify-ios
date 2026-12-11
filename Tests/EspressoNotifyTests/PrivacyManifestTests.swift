// The privacy manifests declare exactly the required-reason APIs and the data
// types the code uses.
//
//   - the real manifests match the real sources (scripts/check-privacy-manifest.py exits 0)
//   - the script catches an API used and not declared, an API declared and not used, a wrong
//     reason code, tracking, a data type outside the allowed list; comments and strings do not count
//   - what the two manifests say, read as property lists: tracking off, the exact data types, the
//     exact API categories and reasons
//
// The script runs through /usr/bin/env python3; its negative cases use a temporary target (a Swift
// file and a manifest written by the test).

import XCTest

final class PrivacyManifestTests: XCTestCase {

    private var packageRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
    private var script: URL { packageRoot.appendingPathComponent("scripts/check-privacy-manifest.py") }
    private var coreManifest: URL { packageRoot.appendingPathComponent("Sources/EspressoNotify/resources/PrivacyInfo.xcprivacy") }
    private var extensionManifest: URL { packageRoot.appendingPathComponent("Sources/EspressoNotifyServiceExtension/PrivacyInfo.xcprivacy") }

    private struct Run { let status: Int32; let output: String }

    private func run(_ arguments: [String]) throws -> Run {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Run(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }


    func testPM1_theManifestsMatchTheSources() throws {
        let result = try run([])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("Sources/EspressoNotify/resources/PrivacyInfo.xcprivacy: ok"))
        XCTAssertTrue(result.output.contains("Sources/EspressoNotifyServiceExtension/PrivacyInfo.xcprivacy: ok"))
    }

    func testPM1b_theFirebasePackageManifestIsCheckedToo() throws {
        // In the development repository the Firebase package sits next to this one; in this package's mirror it does not.
        let fcm = packageRoot.deletingLastPathComponent().appendingPathComponent("sdk-ios-fcm/Sources/EspressoNotifyFCM")
        guard FileManager.default.fileExists(atPath: fcm.path) else { return }
        let result = try run([])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("sdk-ios-fcm/Sources/EspressoNotifyFCM/PrivacyInfo.xcprivacy: ok"), result.output)

        let manifest = try plist(fcm.appendingPathComponent("PrivacyInfo.xcprivacy"))
        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual(Set(dataTypes(manifest)), ["NSPrivacyCollectedDataTypeDeviceID"], "the Firebase token")
        XCTAssertEqual(apis(manifest), [:], "the bridge calls no required-reason API itself")
    }


    private func target(swift: String, manifest: String) throws -> (sources: URL, manifest: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_privacy_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        try swift.write(to: dir.appendingPathComponent("Code.swift"), atomically: true, encoding: .utf8)
        let manifestURL = dir.appendingPathComponent("PrivacyInfo.xcprivacy")
        try manifest.write(to: manifestURL, atomically: true, encoding: .utf8)
        return (dir, manifestURL)
    }

    private func manifest(apis: [(String, [String])] = [], dataTypes: [String] = [], tracking: Bool = false,
                          dataTracking: Bool = false) -> String {
        let apiXML = apis.map { category, reasons in
            "<dict><key>NSPrivacyAccessedAPIType</key><string>\(category)</string><key>NSPrivacyAccessedAPITypeReasons</key><array>"
                + reasons.map { "<string>\($0)</string>" }.joined() + "</array></dict>"
        }.joined()
        let dataXML = dataTypes.map {
            "<dict><key>NSPrivacyCollectedDataType</key><string>\($0)</string><key>NSPrivacyCollectedDataTypeLinked</key><true/>"
                + "<key>NSPrivacyCollectedDataTypeTracking</key><\(dataTracking ? "true" : "false")/>"
                + "<key>NSPrivacyCollectedDataTypePurposes</key><array><string>NSPrivacyCollectedDataTypePurposeAppFunctionality</string></array></dict>"
        }.joined()
        return """
        <?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>NSPrivacyTracking</key><\(tracking ? "true" : "false")/><key>NSPrivacyTrackingDomains</key><array/>
        <key>NSPrivacyCollectedDataTypes</key><array>\(dataXML)</array><key>NSPrivacyAccessedAPITypes</key><array>\(apiXML)</array></dict></plist>
        """
    }

    private func check(swift: String, manifest: String) throws -> Run {
        let t = try target(swift: swift, manifest: manifest)
        return try run(["--sources", t.sources.path, "--manifest", t.manifest.path])
    }

    private let userDefaults = ("NSPrivacyAccessedAPICategoryUserDefaults", ["CA92.1"])
    private let bootTime = ("NSPrivacyAccessedAPICategorySystemBootTime", ["35F9.1"])

    func testPM2_aMatchingTargetPasses() throws {
        let result = try check(swift: "import Foundation\nlet d = UserDefaults(suiteName: \"g\")\n", manifest: manifest(apis: [userDefaults]))
        XCTAssertEqual(result.status, 0, result.output)
    }

    func testPM2b_anApiUsedAndNotDeclaredFails() throws {
        let result = try check(swift: "let up = ProcessInfo.processInfo.systemUptime\nlet d = UserDefaults.standard\n",
                               manifest: manifest(apis: [userDefaults]))
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.output.contains("NSPrivacyAccessedAPICategorySystemBootTime is used"), result.output)
        XCTAssertTrue(result.output.contains("systemUptime"), result.output)
    }

    func testPM2c_anApiDeclaredAndNotUsedFails() throws {
        let result = try check(swift: "let d = UserDefaults.standard\n", manifest: manifest(apis: [userDefaults, bootTime]))
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.output.contains("NSPrivacyAccessedAPICategorySystemBootTime is declared but no source calls it"), result.output)
    }

    func testPM2d_everyCategoryIsFoundBySomeSymbol() throws {
        let cases: [(String, String)] = [
            ("NSPrivacyAccessedAPICategoryFileTimestamp", "let a = try FileManager.default.attributesOfItem(atPath: p)[.modificationDate]"),
            ("NSPrivacyAccessedAPICategoryFileTimestamp", "var s = stat(); stat(path, &s)"),
            ("NSPrivacyAccessedAPICategorySystemBootTime", "let t = mach_absolute_time()"),
            ("NSPrivacyAccessedAPICategoryDiskSpace", "let k = URLResourceKey.volumeAvailableCapacityKey"),
            ("NSPrivacyAccessedAPICategoryDiskSpace", "let free = attrs[.systemFreeSize]"),
            ("NSPrivacyAccessedAPICategoryActiveKeyboards", "let m = UITextInputMode.activeInputModes"),
            ("NSPrivacyAccessedAPICategoryUserDefaults", "@AppStorage(\"k\") var v = 1"),
        ]
        for (category, code) in cases {
            let result = try check(swift: code + "\n", manifest: manifest())
            XCTAssertEqual(result.status, 1, code)
            XCTAssertTrue(result.output.contains("\(category) is used"), "\(code)\n\(result.output)")
        }
    }

    func testPM2e_commentsStringsAndLookalikesDoNotCount() throws {
        let swift = """
        // UserDefaults, systemUptime and mach_absolute_time are only named here
        /* nested /* statfs */ activeInputModes */
        let note = "UserDefaults systemUptime modificationDate"
        let text = \"\"\"
        stat( volumeTotalCapacity
        \"\"\"
        let status = 1                 // a word that merely starts with "stat"
        let statusCode = status
        let upstat = 2
        func statistics() {}
        """
        let result = try check(swift: swift, manifest: manifest())
        XCTAssertEqual(result.status, 0, result.output)
    }

    func testPM2f_aWrongOrMissingReasonFails() throws {
        var result = try check(swift: "let d = UserDefaults.standard\n",
                               manifest: manifest(apis: [("NSPrivacyAccessedAPICategoryUserDefaults", ["35F9.1"])]))
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.output.contains("35F9.1 is not a valid reason code"), result.output)

        result = try check(swift: "let d = UserDefaults.standard\n",
                           manifest: manifest(apis: [("NSPrivacyAccessedAPICategoryUserDefaults", [])]))
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.output.contains("without a reason"), result.output)

        result = try check(swift: "let d = 1\n", manifest: manifest(apis: [("NSPrivacyAccessedAPICategoryMadeUp", ["X.1"])]))
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.output.contains("is not a required-reason API category"), result.output)
    }

    func testPM2g_trackingAndUnknownDataTypesFail() throws {
        var result = try check(swift: "let d = 1\n", manifest: manifest(tracking: true))
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.output.contains("NSPrivacyTracking must be false"), result.output)

        result = try check(swift: "let d = 1\n", manifest: manifest(dataTypes: ["NSPrivacyCollectedDataTypeDeviceID"], dataTracking: true))
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.output.contains("must not be used for tracking"), result.output)

        result = try check(swift: "let d = 1\n", manifest: manifest(dataTypes: ["NSPrivacyCollectedDataTypePreciseLocation"]))
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.output.contains("is not a data type the SDK may collect"), result.output)
    }


    private func plist(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
    }

    private func dataTypes(_ plist: [String: Any]) -> [String] {
        ((plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]]) ?? []).compactMap { $0["NSPrivacyCollectedDataType"] as? String }
    }

    private func apis(_ plist: [String: Any]) -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for entry in (plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]]) ?? [] {
            result[entry["NSPrivacyAccessedAPIType"] as! String] = Set(entry["NSPrivacyAccessedAPITypeReasons"] as! [String])
        }
        return result
    }

    func testPM3_theCoreManifestSaysExactlyWhatTheCoreDoes() throws {
        let core = try plist(coreManifest)
        XCTAssertEqual(core["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((core["NSPrivacyTrackingDomains"] as? [Any])?.count, 0)
        XCTAssertEqual(Set(dataTypes(core)), [
            "NSPrivacyCollectedDataTypeDeviceID", "NSPrivacyCollectedDataTypeUserID", "NSPrivacyCollectedDataTypeName",
            "NSPrivacyCollectedDataTypeProductInteraction", "NSPrivacyCollectedDataTypeOtherDataTypes",
        ])
        // UserDefaults only: its own flags (CA92.1) and the App Group's the extension shares (1C8F.1).
        XCTAssertEqual(apis(core), ["NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1", "1C8F.1"]])
        for entry in core["NSPrivacyCollectedDataTypes"] as! [[String: Any]] {
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
        }
    }

    func testPM3b_theExtensionManifestSaysExactlyWhatTheExtensionDoes() throws {
        let manifest = try plist(extensionManifest)
        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual(Set(dataTypes(manifest)), ["NSPrivacyCollectedDataTypeDeviceID", "NSPrivacyCollectedDataTypeProductInteraction"])
        XCTAssertEqual(apis(manifest), [:], "the extension target calls no required-reason API itself")
    }

    func testPM3c_noDefensiveEntryIsLeftBehind() throws {
        for url in [coreManifest, extensionManifest] {
            let text = try String(contentsOf: url, encoding: .utf8)
            for stale in ["SystemBootTime", "DiskSpace", "FileTimestamp", "DEFENSIVE", "IOS-2 (#844)"] {
                XCTAssertFalse(text.contains(stale), "\(url.lastPathComponent) still mentions \(stale)")
            }
        }
    }
}
