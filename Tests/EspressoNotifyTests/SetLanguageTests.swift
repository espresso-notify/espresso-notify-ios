// feature: metadata.override-locale
// feature: identity.logout
//
// `setLanguage` behaves like the React
// Native one: a device this process already registered gets the new choice at once, in a new registration with the same
// device fields and the user the SDK holds at that moment; nothing of the earlier registration's user is kept.
//
//   - a registered device registers again at once with the new language, the same token, provider and metadata
//   - the identified user goes with it, with the token kept for that user
//   - another user identified since the registration is the one registered, with that user's token only
//   - after a logout (`unregister`) nothing is sent; the next `register` carries the choice
//   - after the erase (`store.eraseAll`, which `wipeLocalData` and `forgetDevice` run) nothing is sent
//   - before any registration, a repeated choice, a forgotten choice: nothing is sent
//   - a registration that fails throws its error and keeps the choice
//   - the record of the registration holds no user and no identity token

import XCTest
@testable import EspressoNotify

final class SetLanguageTests: XCTestCase {

    private let jwtA = "eyJhbGciOiJFUzI1NiIsImtpZCI6ImswMSJ9.eyJzdWIiOiJ1c2VyLWEifQ.c2lnbmF0dXJlQQ"
    private let jwtB = "eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ1c2VyLWIifQ.c2lnbmF0dXJlQg"

    private struct Rig {
        let transport: ScriptedTransport
        let store: EspressoStore
        let devices: EspressoNotifyDevices
    }

    private func rig(transport: ScriptedTransport = ScriptedTransport()) throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_setlang_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let info = DeviceInfo(deviceId: "device-1", appVersion: "1.0.0", osVersion: "17.0", timezone: "UTC", locale: "de-DE")
        let store = EspressoStore(transport: transport, container: dir)
        return Rig(transport: transport, store: store,
                   devices: EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info))
    }

    private func body(_ call: ScriptedTransport.Call) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(call.request.body)) as? [String: Any])
    }

    private func registrations(_ transport: ScriptedTransport) throws -> [[String: Any]] {
        try transport.calls(to: "/v1/devices/register").map(body)
    }

    private func user(_ body: [String: Any]) -> String? { (body["user"] as? [String: Any])?["external_id"] as? String }

    func testSL1_aRegisteredDeviceRegistersAgainAtOnceWithTheSameDeviceFields() async throws {
        let r = try rig()
        try await r.devices.register(token: "ios-token", provider: .fcm, metadata: ["plan": "pro"])
        try await r.devices.setLanguage("pt_BR")

        let sent = try registrations(r.transport)
        XCTAssertEqual(sent.count, 2, "the new choice goes at once, as a new registration")
        guard sent.count == 2 else { return }
        XCTAssertNil(sent[0]["language"])
        XCTAssertEqual(sent[1]["language"] as? String, "pt-BR")
        XCTAssertEqual(sent[1]["pushToken"] as? String, "ios-token")
        XCTAssertEqual(sent[1]["provider"] as? String, "fcm")
        let metadata = try XCTUnwrap(sent[1]["metadata"] as? [String: Any])
        XCTAssertEqual(metadata["plan"] as? String, "pro", "the metadata the app passed goes again")
        XCTAssertEqual(metadata["locale"] as? String, "de-DE", "the language of the device stays in metadata.locale")
        XCTAssertEqual(sent[1]["device_id"] as? String, "device-1")
    }

    func testSL2_theIdentifiedUserGoesWithTheTokenKeptForThatUser() async throws {
        let r = try rig()
        try await r.devices.register(token: "ios-token", user: EspressoNotifyUserTraits(externalId: "user-a", identityToken: jwtA))
        try await r.devices.setLanguage("es")

        let last = try XCTUnwrap(try registrations(r.transport).last)
        XCTAssertEqual(last["language"] as? String, "es")
        XCTAssertEqual(user(last), "user-a")
        XCTAssertEqual(last["identity_token"] as? String, jwtA)
    }

    func testSL3_anotherUserIdentifiedSinceTheRegistrationIsTheOneRegistered() async throws {
        let r = try rig()
        try await r.devices.register(token: "ios-token", user: EspressoNotifyUserTraits(externalId: "user-a", identityToken: jwtA))
        try await r.devices.identify(externalId: "user-b", identityToken: jwtB)
        try await r.devices.setLanguage("es")

        let last = try XCTUnwrap(try registrations(r.transport).last)
        XCTAssertEqual(user(last), "user-b", "the user of now, not the one of the first registration")
        XCTAssertEqual(last["identity_token"] as? String, jwtB)
        let text = String(decoding: try XCTUnwrap(r.transport.calls(to: "/v1/devices/register").last?.request.body), as: UTF8.self)
        XCTAssertFalse(text.contains(jwtA), "the token of the earlier user is not sent")
    }

    func testSL4_afterALogoutNothingIsSentUntilTheNextRegister() async throws {
        let r = try rig()
        try await r.devices.register(token: "ios-token", user: EspressoNotifyUserTraits(externalId: "user-a", identityToken: jwtA))
        try await r.devices.unregister(token: "ios-token")
        let before = r.transport.calls.count

        try await r.devices.setLanguage("es")
        XCTAssertEqual(r.transport.calls.count, before, "no registration follows a logout")

        try await r.devices.register(token: "ios-token")
        let last = try XCTUnwrap(try registrations(r.transport).last)
        XCTAssertEqual(last["language"] as? String, "es", "the choice goes with the next register")
        XCTAssertNil(last["user"], "and the user who left is not in it")
        XCTAssertNil(last["identity_token"])
    }

    func testSL4b_aLogoutThatFailsStillClosesTheRecord() async throws {
        let r = try rig()
        try await r.devices.register(token: "ios-token", user: EspressoNotifyUserTraits(externalId: "user-a", identityToken: jwtA))
        r.transport.script("/v1/devices/unregister", [.failure(URLError(.notConnectedToInternet))])
        _ = try? await r.devices.unregister(token: "ios-token")
        let before = r.transport.calls.count

        try await r.devices.setLanguage("es")
        XCTAssertEqual(r.transport.calls.count, before)
    }

    func testSL5_afterTheEraseNothingIsSent() async throws {
        let r = try rig()
        try await r.devices.register(token: "ios-token", user: EspressoNotifyUserTraits(externalId: "user-a", identityToken: jwtA))
        await r.store.eraseAll()
        let before = r.transport.calls.count

        try await r.devices.setLanguage("es")
        XCTAssertEqual(r.transport.calls.count, before, "wipeLocalData and forgetDevice leave nothing to register")
    }

    func testSL6_nothingIsSentBeforeARegistrationForARepeatedChoiceOrAForgottenOne() async throws {
        let r = try rig()
        try await r.devices.setLanguage("es")
        XCTAssertTrue(r.transport.calls.isEmpty, "before any registration the choice waits for register")

        try await r.devices.register(token: "ios-token")
        XCTAssertEqual(try registrations(r.transport).last?["language"] as? String, "es")
        let afterRegister = r.transport.calls.count

        try await r.devices.setLanguage("es")
        XCTAssertEqual(r.transport.calls.count, afterRegister, "the same choice again changes nothing")

        try await r.devices.setLanguage(nil)
        XCTAssertEqual(r.transport.calls.count, afterRegister, "forgetting the choice sends nothing")
        try await r.devices.register(token: "ios-token")
        XCTAssertNil(try registrations(r.transport).last?["language"], "the next registration goes without language")
    }

    func testSL7_aRegistrationThatFailsThrowsAndKeepsTheChoice() async throws {
        let r = try rig()
        try await r.devices.register(token: "ios-token")
        r.transport.script("/v1/devices/register", [.failure(URLError(.notConnectedToInternet))])
        do {
            try await r.devices.setLanguage("es")
            XCTFail("the failed registration must throw")
        } catch {}
        try await r.devices.register(token: "ios-token")
        XCTAssertEqual(try registrations(r.transport).last?["language"] as? String, "es", "the choice is kept for the next registration")
    }

    func testSL8_theRecordOfTheRegistrationHoldsNoUserAndNoIdentityToken() async throws {
        let r = try rig()
        try await r.devices.register(token: "ios-token", user: EspressoNotifyUserTraits(externalId: "user-a", name: "Ana", identityToken: jwtA))
        let stored = await r.store.registeredDevice
        let device = try XCTUnwrap(stored)
        XCTAssertEqual(device.token, "ios-token")
        XCTAssertNil(device.metadata)
        let dump = String(reflecting: device)
        XCTAssertFalse(dump.contains("user-a") || dump.contains(jwtA) || dump.contains("Ana"), "the record holds the device only")
    }
}
