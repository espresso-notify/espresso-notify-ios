// The public API contains only documented types, with
// product-prefixed names, and no test hooks.
//
// The committed digester baseline (api/EspressoNotify.json, written by
// scripts/api-digester.sh) is the list of public declarations; this suite reads it, so a new
// public type or member cannot appear without the baseline (and this list) being reviewed.

import XCTest

final class PublicAPIBaselineTests: XCTestCase {

    /// The types an integrator may use, by name. Adding one here is a deliberate API decision.
    private static let documentedTypes: Set<String> = [
        "EspressoNotify",
        "EspressoConfig",
        "EspressoProvider",
        "EspressoNotifyLogLevel",
        "EspressoLogLevel",
        "EspressoNotifyError",
        "EspressoNotifyDevices",
        "EspressoNotifyUserTraits",
        "EspressoNotifyPermissionStatus",
        "EspressoNotificationDelegate",
        "EspressoNotificationPresentation",
        "EspressoNotifyOpenedEvent",
        "EspressoNotifySubscription",
        "EspressoSilentPushEvent",
        "EspressoForegroundNotification",
        "EspressoForegroundPresentation",
        "EspressoCapabilities",
    ]

    private func baselineRoot() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("api/EspressoNotify.json")
        let data = try Data(contentsOf: url)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(json["ABIRoot"] as? [String: Any])
    }

    private func topLevelTypes() throws -> [String] {
        let children = try XCTUnwrap(try baselineRoot()["children"] as? [[String: Any]])
        return children.filter { ($0["kind"] as? String) == "TypeDecl" }.compactMap { $0["name"] as? String }
    }

    private func allNames(_ node: [String: Any]) -> [String] {
        var names: [String] = []
        if let name = node["name"] as? String { names.append(name) }
        for child in (node["children"] as? [[String: Any]]) ?? [] { names += allNames(child) }
        return names
    }

    func testPublicTypesAreExactlyTheDocumentedOnes() throws {
        XCTAssertEqual(Set(try topLevelTypes()), Self.documentedTypes)
    }

    func testEveryPublicTypeCarriesTheProductPrefix() throws {
        let unprefixed = try topLevelTypes().filter { !$0.hasPrefix("Espresso") }
        XCTAssertEqual(unprefixed, [], "Public types must be prefixed with the product name")
    }

    func testNoPublicSymbolIsATestHook() throws {
        let hooks = try allNames(baselineRoot()).filter {
            $0.localizedCaseInsensitiveContains("testing") || $0.localizedCaseInsensitiveContains("override")
        }
        XCTAssertEqual(hooks, [], "No test hook may be public")
    }

    func testGenericNamesAreGone() throws {
        let generic: Set<String> = ["LogLevel", "PermissionStatus", "UserTraits", "Devices", "KeychainStore",
                                    "EspressoStore", "NSEHelpers", "PinningDelegate", "EspressoSDK"]
        XCTAssertEqual(Set(try topLevelTypes()).intersection(generic), [])
    }
}
