// feature: metadata.override-locale
//
// `setLanguage` survives a relaunch and the SDK sends the
// time zone again once per change of the device. There is no `setTimezone`.
//
//   - setLanguage("pt-BR") is kept in the Keychain: a new launch registers with it; nil clears it
//   - an invalid tag is refused with one warning and the previous choice (kept on disk too) stays
//   - with consent missing the choice is not written; it is written by the registration after consent
//   - a time zone change registers the device once, with the new zone, the same token and the user of now
//   - the same zone again, and a registration that already sent it, send nothing
//   - no consent, an opt-out, or no registered device: nothing is sent, and the next registration carries the zone
//   - the watcher folds notifications close together into one call after the debounce and stops on `stop()`

import XCTest
@testable import EspressoNotify

final class TimeZoneResendTests: XCTestCase {

    private final class Warnings: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ level: EspressoNotifyLogLevel, _ text: String) {
            guard level == .warn else { return }
            lock.lock(); items.append(text); lock.unlock()
        }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private let info = DeviceInfo(deviceId: "device-1", appVersion: "1.0.0", osVersion: "17.0",
                                  timezone: "America/Sao_Paulo", locale: "de-DE")

    private struct Launch {
        let transport: ScriptedTransport
        let store: EspressoStore
        let devices: EspressoNotifyDevices
        let keychain: KeychainStore
    }

    private func dir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_tz_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// One launch of the app over the same Keychain and container.
    private func launch(_ backend: InMemoryKeychainBackend, container: URL, requireConsent: Bool = false) -> Launch {
        let transport = ScriptedTransport()
        let kc = KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: backend)
        let store = EspressoStore(transport: transport, container: container, requireConsent: requireConsent, keychainStore: kc)
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, keychainStore: kc)
        return Launch(transport: transport, store: store, devices: devices, keychain: kc)
    }

    private func registrations(_ l: Launch) throws -> [[String: Any]] {
        try l.transport.calls(to: "/v1/devices/register").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.request.body)) as? [String: Any])
        }
    }

    // MARK: language

    func testTZ1_theLanguageChoiceSurvivesARelaunchAndNilClearsIt() async throws {
        let backend = InMemoryKeychainBackend()
        let container = try dir()
        let first = launch(backend, container: container)
        try await first.devices.setLanguage("pt-BR")

        let second = launch(backend, container: container)
        try await second.devices.register(token: "ios-token")
        XCTAssertEqual(try registrations(second).last?["language"] as? String, "pt-BR", "the choice came back with the relaunch")

        try await second.devices.setLanguage(nil)
        let third = launch(backend, container: container)
        try await third.devices.register(token: "ios-token")
        XCTAssertNil(try registrations(third).last?["language"], "nil returned to the device language for good")
    }

    func testTZ2_anInvalidTagIsRefusedWithOneWarningAndTheChoiceStays() async throws {
        let warnings = Warnings()
        EspressoLog.level = .warn
        EspressoLog.sink = { level, text in warnings.add(level, text) }
        addTeardownBlock { EspressoLog.sink = nil; EspressoLog.level = .error }

        let backend = InMemoryKeychainBackend()
        let container = try dir()
        let l = launch(backend, container: container)
        try await l.devices.setLanguage("es")
        do {
            try await l.devices.setLanguage("not a tag")
            XCTFail("a text that is not a language tag must throw")
        } catch EspressoNotifyError.invalidArgument {
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(warnings.all.count, 1)
        XCTAssertFalse(warnings.all.joined().contains("not a tag"), "the warning never repeats what the app passed")

        let again = launch(backend, container: container)
        try await again.devices.register(token: "ios-token")
        XCTAssertEqual(try registrations(again).last?["language"] as? String, "es")
    }

    func testTZ3_withConsentMissingTheChoiceIsNotWrittenUntilARegistrationAfterConsent() async throws {
        let backend = InMemoryKeychainBackend()
        let container = try dir()
        let l = launch(backend, container: container, requireConsent: true)
        try await l.devices.setLanguage("es")
        XCTAssertNil(l.keychain.string(forKey: KeychainStore.Keys.language), "nothing is kept while consent is missing")

        await l.store.setConsentGiven(true, keychainStore: l.keychain)
        try await l.devices.register(token: "ios-token")
        XCTAssertEqual(l.keychain.string(forKey: KeychainStore.Keys.language), "es")
    }

    // MARK: time zone

    func testTZ4_aTimeZoneChangeRegistersOnceWithTheNewZone() async throws {
        let l = launch(InMemoryKeychainBackend(), container: try dir())
        try await l.devices.register(token: "ios-token", metadata: ["plan": "pro"])
        await l.devices.timeZoneDidChange(to: "Europe/Lisbon")

        let sent = try registrations(l)
        XCTAssertEqual(sent.count, 2)
        guard sent.count == 2 else { return }
        XCTAssertEqual(sent[0]["timezone"] as? String, "America/Sao_Paulo")
        XCTAssertEqual(sent[1]["timezone"] as? String, "Europe/Lisbon")
        XCTAssertEqual(sent[1]["pushToken"] as? String, "ios-token")
        XCTAssertEqual((sent[1]["metadata"] as? [String: Any])?["plan"] as? String, "pro")
    }

    func testTZ5_theSameZoneAgainSendsNothing() async throws {
        let l = launch(InMemoryKeychainBackend(), container: try dir())
        try await l.devices.register(token: "ios-token")
        await l.devices.timeZoneDidChange(to: "America/Sao_Paulo")
        XCTAssertEqual(try registrations(l).count, 1, "the zone of the registration is the zone now")

        await l.devices.timeZoneDidChange(to: "Europe/Lisbon")
        await l.devices.timeZoneDidChange(to: "Europe/Lisbon")
        XCTAssertEqual(try registrations(l).count, 2, "one call per change")
    }

    func testTZ6_withoutConsentOrAfterOptOutOrWithoutADeviceNothingIsSent() async throws {
        // no registered device
        let none = launch(InMemoryKeychainBackend(), container: try dir())
        await none.devices.timeZoneDidChange(to: "Europe/Lisbon")
        XCTAssertTrue(none.transport.calls.isEmpty)
        try await none.devices.register(token: "ios-token")
        XCTAssertEqual(try registrations(none).last?["timezone"] as? String, "Europe/Lisbon", "the next registration carries the zone")

        // consent revoked after the registration
        let consent = launch(InMemoryKeychainBackend(), container: try dir(), requireConsent: true)
        await consent.store.setConsentGiven(true, keychainStore: consent.keychain)
        try await consent.devices.register(token: "ios-token")
        await consent.store.setConsentGiven(false, keychainStore: consent.keychain)
        await consent.devices.timeZoneDidChange(to: "Europe/Lisbon")
        XCTAssertEqual(try registrations(consent).count, 1, "no consent, no call")

        // opt-out
        let off = launch(InMemoryKeychainBackend(), container: try dir())
        try await off.devices.register(token: "ios-token")
        await off.store.setSDKDisabled(true)
        await off.devices.timeZoneDidChange(to: "Europe/Lisbon")
        XCTAssertEqual(try registrations(off).count, 1, "an opt-out sends nothing")
    }

    // MARK: watcher

    func testTZ7_theWatcherFoldsCloseNotificationsIntoOneCallAndStopsOnStop() async throws {
        final class Calls: @unchecked Sendable {
            private let lock = NSLock(); private var zones: [String] = []
            func add(_ z: String) { lock.lock(); zones.append(z); lock.unlock() }
            var all: [String] { lock.lock(); defer { lock.unlock() }; return zones }
        }
        let center = NotificationCenter()
        let calls = Calls()
        let watcher = TimeZoneWatcher(center: center, debounce: 0.2, currentZone: { "Asia/Tokyo" }, onChange: { calls.add($0) })
        watcher.start()
        watcher.start()
        for _ in 0..<3 { center.post(name: .NSSystemTimeZoneDidChange, object: nil) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(calls.all.isEmpty, "nothing before the debounce ends")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(calls.all, ["Asia/Tokyo"], "three notifications, one call")

        watcher.stop()
        center.post(name: .NSSystemTimeZoneDidChange, object: nil)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(calls.all.count, 1, "stopped")
    }

    func testTZ7b_theDefaultDebounceIsFiveSeconds() {
        let mirror = Mirror(reflecting: TimeZoneWatcher(onChange: { _ in }))
        XCTAssertEqual(mirror.children.first { $0.label == "debounce" }?.value as? TimeInterval, 5)
    }
}
