// Register and identify send the optional device and user metadata, with
// the rules of the React Native SDK: developer values win over the collected ones, JSON values
// only, at most 4096 bytes serialized, and a refused value sends nothing.
//
//   - register: the device metadata merged over os_version, locale and app_version (fixture body)
//   - register: a developer key overrides the collected one; without metadata nothing changes
//   - identify: user.metadata inside the user object, next to external_id and name
//   - the 4096-byte limit and the JSON-only rule, on register, identify and updateMetadata
//
// Bodies are checked against the generated fixture register_request.json (its metadata and user).

import XCTest
@testable import EspressoNotify

final class MetadataTests: XCTestCase {

    private var fixture: [String: Any] = [:]

    override func setUpWithError() throws {
        try super.setUpWithError()
        fixture = try ContractFixtures.object("register_request.json")
    }

    private var info: DeviceInfo {
        DeviceInfo(deviceId: fixture["device_id"] as! String, appVersion: fixture["app_version"] as? String,
                   osVersion: fixture["os_version"] as! String, timezone: fixture["timezone"] as! String,
                   locale: fixture["language"] as! String)
    }

    private func makeDevices(_ transport: ScriptedTransport) throws -> EspressoNotifyDevices {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_meta_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = EspressoStore(transport: transport, container: dir)
        return EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info)
    }

    private func body(_ transport: ScriptedTransport, _ path: String) throws -> [String: Any] {
        try transport.body(of: try transport.call(path, -1))
    }

    private var token: String { fixture["pushToken"] as! String }
    private var user: [String: Any] { fixture["user"] as! [String: Any] }
    private var fixtureMetadata: [String: Any] { fixture["metadata"] as! [String: Any] }


    func testMD1_registerMergesTheDeveloperMetadataOverTheCollectedOne() async throws {
        let transport = ScriptedTransport()
        let devices = try makeDevices(transport)

        try await devices.register(
            token: token,
            user: EspressoNotifyUserTraits(externalId: user["external_id"] as? String, name: user["name"] as? String),
            metadata: fixtureMetadata)

        let sent = try body(transport, "/v1/devices/register")
        let metadata = try XCTUnwrap(sent["metadata"] as? [String: Any])
        XCTAssertEqual(metadata["plan"] as? String, fixtureMetadata["plan"] as? String, "the developer's value")
        XCTAssertEqual(metadata["os_version"] as? String, fixture["os_version"] as? String, "and the collected ones stay")
        XCTAssertEqual(metadata["locale"] as? String, fixture["language"] as? String)
        XCTAssertEqual(metadata["app_version"] as? String, fixture["app_version"] as? String)
        let sentUser = try XCTUnwrap(sent["user"] as? [String: Any])
        XCTAssertEqual(sentUser["external_id"] as? String, user["external_id"] as? String)
        XCTAssertEqual(sentUser["name"] as? String, user["name"] as? String)
        let accepted = Set(fixture.keys)
        XCTAssertTrue(Set(sent.keys).isSubset(of: accepted), "unknown keys: \(Set(sent.keys).subtracting(accepted))")
    }


    func testMD2_aDeveloperKeyWinsAndNoMetadataChangesNothing() async throws {
        let transport = ScriptedTransport()
        let devices = try makeDevices(transport)

        try await devices.register(token: token, metadata: ["os_version": "custom-os", "locale": "xx-XX", "nested": ["a": [1, 2, 3]]])
        var metadata = try XCTUnwrap(try body(transport, "/v1/devices/register")["metadata"] as? [String: Any])
        XCTAssertEqual(metadata["os_version"] as? String, "custom-os")
        XCTAssertEqual(metadata["locale"] as? String, "xx-XX")
        XCTAssertEqual(metadata["app_version"] as? String, fixture["app_version"] as? String, "untouched")
        XCTAssertEqual((metadata["nested"] as? [String: Any])?["a"] as? [Int], [1, 2, 3])

        try await devices.register(token: token)
        metadata = try XCTUnwrap(try body(transport, "/v1/devices/register")["metadata"] as? [String: Any])
        XCTAssertEqual(Set(metadata.keys), ["os_version", "locale", "app_version"], "as before")
        XCTAssertEqual(metadata["os_version"] as? String, fixture["os_version"] as? String)
    }


    func testMD3_identifySendsUserMetadataInsideTheUserObject() async throws {
        let transport = ScriptedTransport()
        let devices = try makeDevices(transport)
        await devices.store.setLastToken(token)

        try await devices.identify(
            externalId: user["external_id"] as! String, user: EspressoNotifyUserTraits(name: user["name"] as? String),
            metadata: fixtureMetadata)

        let sent = try body(transport, "/v1/devices/identify")
        XCTAssertEqual(Set(sent.keys), ["pushToken", "user"])
        let sentUser = try XCTUnwrap(sent["user"] as? [String: Any])
        XCTAssertEqual(Set(sentUser.keys), ["external_id", "name", "metadata"])
        XCTAssertEqual(sentUser["metadata"] as? [String: String], fixtureMetadata as? [String: String])
        XCTAssertEqual(sentUser["external_id"] as? String, user["external_id"] as? String)

        try await devices.identify(externalId: "someone-else")
        let plain = try XCTUnwrap(try body(transport, "/v1/devices/identify")["user"] as? [String: Any])
        XCTAssertNil(plain["metadata"], "no metadata given, none sent")
    }


    /// A metadata object whose JSON is exactly `bytes` long: {"k":"xxx"} is 8 bytes of frame.
    private func metadata(ofBytes bytes: Int, character: String = "x") -> [String: Any] {
        let unit = character.utf8.count
        precondition((bytes - 8) % unit == 0)
        return ["k": String(repeating: character, count: (bytes - 8) / unit)]
    }

    func testMD4_theLimitIs4096SerializedBytesOnEveryCall() async throws {
        for operation in ["register", "identify", "updateMetadata"] {
            let transport = ScriptedTransport()
            let devices = try makeDevices(transport)
            await devices.store.setLastToken(token)

            func send(_ metadata: [String: Any]) async throws {
                switch operation {
                case "register": try await devices.register(token: token, metadata: metadata)
                case "identify": try await devices.identify(externalId: "u", metadata: metadata)
                default: try await devices.updateMetadata(metadata)
                }
            }
            // Registers add the collected keys, so leave room for them.
            let room = operation == "register" ? 4096 - 90 : 4096
            let exact = operation == "register" ? ["k": String(repeating: "x", count: 3000)] : metadata(ofBytes: room)
            try await send(exact)
            XCTAssertEqual(transport.calls.count, 1, "\(operation): within the limit it goes")

            if operation != "register" {
                do { try await send(metadata(ofBytes: 4097)); XCTFail("\(operation): 4097 bytes must throw") }
                catch EspressoNotifyError.invalidArgument { /* the byte after the limit */ }
                XCTAssertEqual(transport.calls.count, 1)
            }
            let over: [String: Any] = ["k": String(repeating: "x", count: 4097)]
            do { try await send(over); XCTFail("\(operation) must throw") }
            catch EspressoNotifyError.invalidArgument(let reason) {
                XCTAssertTrue(reason.contains("4096"), reason)
                XCTAssertTrue(reason.contains(operation), reason)
            }
            XCTAssertEqual(transport.calls.count, 1, "\(operation): nothing was sent for the large one")
        }
    }

    func testMD4b_theLimitCountsBytesNotCharacters() async throws {
        let transport = ScriptedTransport()
        let devices = try makeDevices(transport)
        await devices.store.setLastToken(token)
        // 2044 two-byte characters + 8 bytes of frame = exactly 4096.
        try await devices.updateMetadata(metadata(ofBytes: 4096, character: "é"))
        XCTAssertEqual(transport.calls.count, 1)
        // One more character is 4098 bytes.
        do { try await devices.updateMetadata(["k": String(repeating: "é", count: 2045)]); XCTFail("must throw") }
        catch EspressoNotifyError.invalidArgument { /* expected */ }
        XCTAssertEqual(transport.calls.count, 1)
    }

    private final class NotJSON {}

    func testMD4c_onlyJsonValuesAreAccepted() async throws {
        let transport = ScriptedTransport()
        let devices = try makeDevices(transport)
        await devices.store.setLastToken(token)
        let bad: [[String: Any]] = [
            ["when": Date()], ["object": NotJSON()], ["nan": Double.nan], ["inf": Double.infinity],
            ["nested": ["deep": Date()]], ["data": Data([1, 2])],
        ]
        for metadata in bad {
            for call in 0..<3 {
                do {
                    switch call {
                    case 0: try await devices.register(token: token, metadata: metadata)
                    case 1: try await devices.identify(externalId: "u", metadata: metadata)
                    default: try await devices.updateMetadata(metadata)
                    }
                    XCTFail("\(metadata) must throw")
                } catch EspressoNotifyError.invalidArgument(let reason) {
                    XCTAssertTrue(reason.contains("JSON"), reason)
                }
            }
        }
        XCTAssertEqual(transport.calls.count, 0, "nothing was sent")
        // The good JSON types pass.
        try await devices.updateMetadata(["s": "a", "n": 1, "d": 1.5, "b": true, "z": NSNull(), "a": [1, "x"], "o": ["k": "v"]])
        XCTAssertEqual(transport.calls.count, 1)
    }
}

// feature: metadata.update
// feature: metadata.size-limit
