// SDK half — the app's metadata survives a token rotation.
//
// The backend keeps the metadata per device_id: `PUT /v1/devices/metadata` replaces the object, and a
// register of a device_id it already holds merges the incoming metadata per top-level key and removes a
// key sent as null (the proof that the stored object survives is the backend test). The
// obligation of the SDK is to send a rotation request that carries the device_id of the registration and
// nothing that would erase an app key. A recording transport plays the backend's rules over the requests
// the SDK sent, so the assertions read the metadata the backend would hold.
//
//   - register, `updateMetadata`, then a token rotation: the stored metadata still holds every
//     `updateMetadata` key.
//   - The rotation request carries the device_id of the first register, the new `pushToken`, and in
//     `metadata` only the automatic fields: no app key, and no value sent as null.
//   - The `updateMetadata` request is the metadata_update fixture: the replace call is unchanged.
//
// feature: metadata.register-merge

import XCTest
@testable import EspressoNotify

final class MetadataRotationTests: XCTestCase {

    private var register: [String: Any] = [:]
    private var update: [String: Any] = [:]

    override func setUpWithError() throws {
        try super.setUpWithError()
        register = try ContractFixtures.object("register_request.json")
        update = try ContractFixtures.object("metadata_update.json")
    }

    private let oldToken = "apns-token-before-rotation"
    private let newToken = "apns-token-after-rotation"
    private var deviceId: String { register["device_id"] as! String }
    private var appMetadata: [String: Any] { register["metadata"] as! [String: Any] }
    private var updatedMetadata: [String: Any] { update["metadata"] as! [String: Any] }

    private func makeRig() throws -> (transport: ScriptedTransport, devices: EspressoNotifyDevices, observer: TokenRefreshObserver) {
        let transport = ScriptedTransport()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_meta_rotation_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = EspressoStore(transport: transport, container: dir)
        let info = DeviceInfo(deviceId: deviceId, appVersion: register["app_version"] as? String,
                              osVersion: register["os_version"] as! String, timezone: register["timezone"] as! String,
                              locale: register["language"] as! String)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, provider: .apns)
        let observer = TokenRefreshObserver(devices: devices, store: store, deviceId: deviceId)
        return (transport, devices, observer)
    }

    /// Register with an app key, replace the metadata with the fixture's, rotate the token.
    private func registerUpdateRotate() async throws -> ScriptedTransport {
        let rig = try makeRig()
        try await rig.devices.register(token: oldToken, metadata: appMetadata)
        try await rig.devices.updateMetadata(updatedMetadata)
        await rig.observer.onToken(newToken, provider: .apns)
        return rig.transport
    }

    /// What the backend holds after the requests the SDK sent: replace on `/metadata`, per-key merge on register.
    private func storedMetadata(_ transport: ScriptedTransport) throws -> [String: Any] {
        var stored: [String: Any] = [:]
        for call in transport.calls {
            let body = try transport.body(of: call)
            switch call.request.path {
            case "/v1/devices/register":
                guard let incoming = body["metadata"] as? [String: Any] else { continue }
                for (key, value) in incoming {
                    if value is NSNull { stored.removeValue(forKey: key) } else { stored[key] = value }
                }
            case "/v1/devices/metadata":
                stored = (body["metadata"] as? [String: Any]) ?? [:]
            default: break
            }
        }
        return stored
    }

    func testMR1_theMetadataOfUpdateMetadataIsStillStoredAfterTheTokenRotates() async throws {
        let transport = try await registerUpdateRotate()

        let stored = try storedMetadata(transport)
        for (key, value) in updatedMetadata {
            XCTAssertEqual(stored[key] as? String, value as? String, "\(key) of updateMetadata survives the rotation")
        }
        XCTAssertEqual(stored["os_version"] as? String, register["os_version"] as? String, "the automatic fields are refreshed, not lost")
    }

    func testMR2_theRotationRequestCarriesTheDeviceIdAndOnlyTheAutomaticMetadataWithNoNull() async throws {
        let transport = try await registerUpdateRotate()

        XCTAssertEqual(transport.calls(to: "/v1/devices/register").count, 2, "one register and one rotation")
        let rotation = try transport.body(of: try transport.call("/v1/devices/register", -1))
        XCTAssertEqual(rotation["pushToken"] as? String, newToken)
        XCTAssertEqual(rotation["device_id"] as? String, deviceId)
        let metadata = try XCTUnwrap(rotation["metadata"] as? [String: Any])
        XCTAssertEqual(Set(metadata.keys), ["locale", "app_version", "os_version"], "no app key travels on a rotation")
        XCTAssertFalse(metadata.values.contains { $0 is NSNull }, "no automatic key is sent as null")
    }

    func testMR3_theUpdateMetadataRequestIsTheBodyOfTheFixture() async throws {
        let transport = try await registerUpdateRotate()

        XCTAssertEqual(transport.calls(to: "/v1/devices/metadata").count, 1)
        let sent = try transport.body(of: try transport.call("/v1/devices/metadata"))
        XCTAssertEqual(Set(sent.keys), Set(update.keys), "the same keys as the generated fixture")
        XCTAssertEqual(NSDictionary(dictionary: try XCTUnwrap(sent["metadata"] as? [String: Any])),
                       NSDictionary(dictionary: updatedMetadata))
        XCTAssertEqual(sent["push_token"] as? String, oldToken, "the token the device was registered with")
    }
}
