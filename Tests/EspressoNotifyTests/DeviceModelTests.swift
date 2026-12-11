// DeviceModelTests — the brand and the model of the device.
//
//   - a known hardware identifier travels with its marketing name ("iPhone16,2" → "iPhone 15 Pro Max")
//   - an unknown hardware identifier travels as it is (the fallback of the table)
//   - the register body carries the brand and the model, top-level, beside app_version and os_version
//   - a device that reports neither sends neither field
//   - the personal name the person gave the device is never read (the sources say so)

import XCTest
@testable import EspressoNotify

final class DeviceModelTests: XCTestCase {

    /// The root of the package, the way DocumentationTests finds it.
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private var sources: URL { root.appendingPathComponent("Sources/EspressoNotify") }

    private func makeStore(transport: any EspressoTransporting) -> EspressoStore {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("espresso_device_model_test_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return EspressoStore(transport: transport, container: tmp)
    }

    // MARK: - the table of the SDK

    func testDM1AKnownIdentifierTravelsWithItsMarketingName() {
        XCTAssertEqual(DeviceModel.marketingName(for: "iPhone16,2"), "iPhone 15 Pro Max")
        XCTAssertEqual(DeviceModel.marketingName(for: "iPhone15,3"), "iPhone 14 Pro Max")
        XCTAssertEqual(DeviceModel.marketingName(for: "iPhone14,7"), "iPhone 14")
        XCTAssertEqual(DeviceModel.brand, "Apple")
    }

    func testDM2AnUnknownIdentifierTravelsAsItIs() {
        XCTAssertEqual(DeviceModel.marketingName(for: "iPhone99,9"), "iPhone99,9",
                       "an identifier the table does not know travels as it is")
        XCTAssertEqual(DeviceModel.marketingName(for: "  iPhone99,9  "), "iPhone99,9",
                       "the identifier is trimmed")
        XCTAssertEqual(DeviceModel.marketingName(for: ""), "",
                       "nothing is invented when the platform says nothing")
    }

    func testDM2bTheTableKnowsNoEmptyName() {
        for (identifier, name) in DeviceModel.marketingNames {
            XCTAssertFalse(identifier.isEmpty, "an empty identifier cannot be in the table")
            XCTAssertFalse(name.isEmpty, "the marketing name of \(identifier) is empty")
            XCTAssertEqual(DeviceModel.marketingName(for: identifier), name)
        }
    }

    // MARK: - the register body

    func testDM3TheRegisterBodyCarriesTheBrandAndTheModel() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        let info = DeviceInfo(deviceId: "device-1", appVersion: "1.0.0", osVersion: "18.0",
                              timezone: "UTC", locale: "en-US",
                              deviceBrand: "Apple", deviceModel: "iPhone 15 Pro Max")
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)

        _ = try await devices.register(token: "token")

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertEqual(json["device_brand"] as? String, "Apple")
        XCTAssertEqual(json["device_model"] as? String, "iPhone 15 Pro Max")
        XCTAssertEqual(json["os_version"] as? String, "18.0", "the model travels with the version of the system")
    }

    func testDM4ADeviceThatReportsNeitherSendsNeitherField() async throws {
        let transport = DecodingTransport()
        let store = makeStore(transport: transport)
        let info = DeviceInfo(deviceId: "device-1", appVersion: "1.0.0", osVersion: "18.0",
                              timezone: "UTC", locale: "en-US")
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)

        _ = try await devices.register(token: "token")

        let body = try XCTUnwrap(transport.calls.first?.request.body)
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertNil(json["device_brand"])
        XCTAssertNil(json["device_model"])
    }

    // MARK: - the personal name of the device is never read

    /// The source without the comments: a comment that names the field is not a read of it.
    private func code(of text: String) -> String {
        var out = text.replacingOccurrences(of: "/\\*[\\s\\S]*?\\*/", with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: "//[^\\n]*", with: "", options: .regularExpression)
        return out
    }

    func testDM5ThePersonalNameOfTheDeviceIsNeverRead() throws {
        var offenders: [String] = []
        for folder in try FileManager.default.subpathsOfDirectory(atPath: sources.path) where folder.hasSuffix(".swift") {
            let file = sources.appendingPathComponent(folder)
            let text = code(of: try String(contentsOf: file, encoding: .utf8))
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                // The name the person gave the device is `UIDevice.current.name`: it is personal data and is
                // never collected.
                if line.contains("UIDevice.current") && line.contains(".name") {
                    offenders.append("\(folder):\(number + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
            if text.contains("deviceName") {
                offenders.append("\(folder): reads `deviceName`")
            }
        }
        XCTAssertEqual(offenders, [], "the personal name of the device is never read")
    }
}

// feature: devices.brand-model
