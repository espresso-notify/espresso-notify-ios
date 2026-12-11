// feature: metadata.language
// feature: metadata.override-locale
//
// The iOS SDK follows the language contract of the SDKs
// (the shared contract file, read here): `locale` is the preferred language of the device, with its region, and
// goes in `metadata.locale`; `language` is written only by the explicit choice of the app (`setLanguage`).
//
// The wire names, the example and the status of the row come from the contract, so a change of the contract fails
// this test until the SDK follows it. The contract lives outside this package: a copy of this package taken
// out of the repository (the public mirror) skips the suite instead of failing.

import XCTest
@testable import EspressoNotify

final class SDKLocaleContractTests: XCTestCase {

    private var contract: [String: Any] = [:]

    override func setUpWithError() throws {
        try super.setUpWithError()
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("i18n/sdk-locale-contract.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("i18n/sdk-locale-contract.json is not next to this package (it is out of the monorepo)")
        }
        contract = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func field(_ name: String) throws -> [String: Any] {
        try XCTUnwrap((contract["fields"] as? [String: Any])?[name] as? [String: Any], name)
    }

    private var row: [String: Any] { ((contract["sdks"] as? [String: Any])?["sdk-ios"] as? [String: Any]) ?? [:] }

    /// A device whose preferred languages are `tags`, registered once through the real `register`.
    private func register(preferred tags: [String], current: String = "en_US",
                          choose: (EspressoNotifyDevices) async throws -> Void = { _ in }) async throws -> [String: Any] {
        let transport = ScriptedTransport()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_locale_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let info = DeviceInfo(deviceId: "device-1", appVersion: "1.0.0", osVersion: "17.0", timezone: "UTC",
                              locale: DeviceInfo.deviceLocale(preferredLanguages: tags, currentIdentifier: current))
        let devices = EspressoNotifyDevices(transport: transport, store: EspressoStore(transport: transport, container: dir), deviceInfo: info)
        try await choose(devices)
        try await devices.register(token: "ios-token")
        return try transport.body(of: try transport.call("/v1/devices/register", -1))
    }

    private func value(_ body: [String: Any], _ wire: String) -> String? {
        var node: Any? = body
        for part in wire.split(separator: ".") { node = (node as? [String: Any])?[String(part)] }
        return node as? String
    }

    func testTheContractNamesTheWireFieldsThisSuiteReads() throws {
        XCTAssertEqual(try field("locale")["wire"] as? String, "metadata.locale")
        XCTAssertEqual(try field("language")["wire"] as? String, "language")
        XCTAssertNil(try field("ownText")["wire"] as? String)
    }

    func testEveryRowOfThisSDKIsOk() {
        for name in ["locale", "language", "ownText"] {
            XCTAssertEqual((row[name] as? [String: Any])?["status"] as? String, "ok", "\(name) of sdk-ios")
        }
    }

    func testLocaleIsThePreferredLanguageWithItsRegionInTheLocaleField() async throws {
        let locale = try field("locale")
        let example = try XCTUnwrap(locale["example"] as? String)
        let body = try await register(preferred: [example, "en-US"])
        XCTAssertEqual(value(body, try XCTUnwrap(locale["wire"] as? String)), example)
        XCTAssertNil(value(body, try XCTUnwrap(try field("language")["wire"] as? String)),
                     "the language of the device is not the explicit language")
    }

    func testAPtBRPhoneSetToTheRegionOfTheUSSendsPtBRAndNeverTheRegionAlone() async throws {
        let body = try await register(preferred: ["pt-BR", "en-US"], current: "en_US")
        XCTAssertEqual(value(body, "metadata.locale"), "pt-BR")
        let sent = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        XCTAssertFalse(sent.contains("\"US\"") || sent.contains("\"BR\""), "the region alone is never sent")
    }

    func testLanguageIsWrittenOnlyByTheChoiceOfTheApp() async throws {
        let language = try field("language")
        let example = try XCTUnwrap(language["example"] as? String)
        let wire = try XCTUnwrap(language["wire"] as? String)

        let chosen = try await register(preferred: ["de-DE"]) { try await $0.setLanguage(example) }
        XCTAssertEqual(value(chosen, wire), example)
        XCTAssertEqual(value(chosen, "metadata.locale"), "de-DE", "the device language stays in metadata.locale")

        let none = try await register(preferred: ["de-DE"])
        XCTAssertNil(value(none, wire))
    }

    func testSetLanguageNormalizesRefusesAndForgets() async throws {
        let normalized = try await register(preferred: ["en-US"]) { try await $0.setLanguage(" pt_BR ") }
        XCTAssertEqual(value(normalized, "language"), "pt-BR")

        for bad in ["pt BR", "1234", "português", String(repeating: "a", count: 17), "pt-"] {
            XCTAssertThrowsError(try LanguageChoice().set(bad), bad) { error in
                guard case EspressoNotifyError.invalidArgument = error else { return XCTFail("\(error)") }
            }
        }

        let kept = try await register(preferred: ["en-US"]) { devices in
            try await devices.setLanguage("es")
            do {
                try await devices.setLanguage("not a tag")
                XCTFail("a text that is not a language tag must throw")
            } catch EspressoNotifyError.invalidArgument {
            } catch { XCTFail("\(error)") }
        }
        XCTAssertEqual(value(kept, "language"), "es", "a refused tag leaves the previous choice")

        let forgotten = try await register(preferred: ["en-US"]) { devices in
            try await devices.setLanguage("es")
            try await devices.setLanguage(nil)
        }
        XCTAssertNil(value(forgotten, "language"))
        let emptied = try await register(preferred: ["en-US"]) { devices in
            try await devices.setLanguage("es")
            try await devices.setLanguage("  ")
        }
        XCTAssertNil(value(emptied, "language"))
    }
}
