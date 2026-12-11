// Manifest guard for the core package.
//
// The Swift package is named `EspressoNotify`, exposes the products `EspressoNotify`
// and `EspressoNotifyServiceExtension`, and contains no Firebase dependency (Firebase
// lives in the separate package sdk-ios-fcm). The manifest is read as text (comment
// lines dropped) so the guard needs no network and no Firebase checkout.

import XCTest

final class PackageManifestTests: XCTestCase {

    private func manifestCode() throws -> String {
        let manifest = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // EspressoNotifyTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // sdk-ios
            .appendingPathComponent("Package.swift")
        let text = try String(contentsOf: manifest, encoding: .utf8)
        return text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    func testPackageIsNamedEspressoNotify() throws {
        XCTAssertTrue(try manifestCode().contains("name: \"EspressoNotify\","),
                      "The package must be named EspressoNotify")
    }

    func testProductsAreExactlyTheCoreAndTheServiceExtension() throws {
        let code = try manifestCode()
        let products = code.components(separatedBy: ".library(name: \"").dropFirst()
            .compactMap { $0.components(separatedBy: "\"").first }
        XCTAssertEqual(products, ["EspressoNotify", "EspressoNotifyServiceExtension"],
                       "Products must be EspressoNotify and EspressoNotifyServiceExtension, nothing else")
    }

    func testManifestHasNoFirebaseAndNoPackageDependency() throws {
        let code = try manifestCode()
        XCTAssertFalse(code.lowercased().contains("firebase"),
                       "The core package must not mention Firebase")
        XCTAssertFalse(code.contains(".package("),
                       "The core package must declare no package dependency")
    }
}
