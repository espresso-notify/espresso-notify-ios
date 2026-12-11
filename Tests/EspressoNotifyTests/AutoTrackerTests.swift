// `autoTrack` reports `app_opened` and permission changes without app code.
//
//   - an activation reports one app_opened (the contract body); the session ends when the app resigns
//   - a permission change is reported as a `permission` lifecycle event; the first status is only a baseline
//   - the last status is kept, so a change made while the app was closed is seen at the next launch
//   - nothing is reported, or kept, while consent is missing or the SDK is disabled
//   - an app that starts while already active reports that activation once
//   - autoTrack off starts nothing; the running SDK starts the tracker; a stopped tracker is silent
//
// A private NotificationCenter stands in for UIKit's, so the lifecycle is driven by the test.
// The app_opened body is read against the generated fixture track_request.json.

import XCTest
@testable import EspressoNotify

private actor PermissionBox {
    var status: EspressoNotifyPermissionStatus = .undetermined
    func set(_ s: EspressoNotifyPermissionStatus) { status = s }
    func get() -> EspressoNotifyPermissionStatus { status }
}

final class AutoTrackerTests: XCTestCase {

    private let token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"
    private let track = "/v1/notifications/track"
    private let lifecycle = "/v1/devices/lifecycle"

    private struct Rig {
        let center: NotificationCenter
        let tracker: AutoTracker
        let store: EspressoStore
        let transport: ScriptedTransport
        let keychain: KeychainStore
        let permission: PermissionBox
    }

    private func makeRig(requireConsent: Bool = false, active: Bool = false, keychain: KeychainStore? = nil,
                         transport: ScriptedTransport = ScriptedTransport(), start: Bool = true) async throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_auto_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let kc = keychain ?? KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: InMemoryKeychainBackend())
        let store = EspressoStore(transport: transport, container: dir, requireConsent: requireConsent, keychainStore: kc)
        await store.setLastToken(token)
        let center = NotificationCenter()
        let permission = PermissionBox()
        let tracker = AutoTracker(
            center: center, eventTracker: EventTracker(store: store), lifecycleTracker: LifecycleTracker(store: store),
            store: store, keychain: kc, permission: { await permission.get() }, isActive: { active })
        if start { tracker.start() }
        return Rig(center: center, tracker: tracker, store: store, transport: transport, keychain: kc, permission: permission)
    }

    private func activate(_ rig: Rig) { rig.center.post(name: AutoTracker.didBecomeActive, object: nil) }
    private func resign(_ rig: Rig) { rig.center.post(name: AutoTracker.willResignActive, object: nil) }

    private func settle(_ rig: Rig, tracks: Int? = nil, lifecycles: Int? = nil) async throws {
        for _ in 0..<300 {
            let t = rig.transport.calls(to: track).count, l = rig.transport.calls(to: lifecycle).count
            if (tracks ?? t) <= t && (lifecycles ?? l) <= l { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 80_000_000)      // time for a wrongful extra event to show
    }

    private func events(_ rig: Rig) throws -> [[String: Any]] {
        try rig.transport.calls(to: track).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.request.body)) as? [String: Any])
        }
    }


    func testAT1_anActivationReportsOneAppOpenedAndTheSessionEndsOnResign() async throws {
        let rig = try await makeRig()

        activate(rig)
        try await settle(rig, tracks: 1)
        let first = try events(rig)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0]["event"] as? String, "app_opened")
        XCTAssertEqual(first[0]["notification_id"] as? Int, 0)
        XCTAssertEqual(first[0]["push_token"] as? String, token)
        let accepted = Set(try ContractFixtures.object("track_request.json").keys)
        XCTAssertTrue(Set(first[0].keys).isSubset(of: accepted))

        activate(rig)                                       // control centre closed: same session
        activate(rig)
        try await settle(rig)
        XCTAssertEqual(try events(rig).count, 1, "one per foreground session")

        resign(rig)
        activate(rig)                                       // the next foreground
        try await settle(rig, tracks: 2)
        XCTAssertEqual(try events(rig).count, 2)
    }


    func testAT2_aPermissionChangeIsReportedAndTheFirstStatusIsOnlyABaseline() async throws {
        let rig = try await makeRig()
        await rig.permission.set(.undetermined)

        activate(rig)
        try await settle(rig, tracks: 1)
        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 0, "the first status is a baseline, not a change")
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.permissionStatus), "undetermined")

        await rig.permission.set(.granted)                 // the user taps Allow on the system prompt
        resign(rig)
        activate(rig)
        try await settle(rig, lifecycles: 1)
        let sent = try XCTUnwrap(rig.transport.calls(to: lifecycle).first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(sent.request.body)) as? [String: Any])
        XCTAssertEqual(body["kind"] as? String, "permission")
        XCTAssertEqual(body["from"] as? String, "undetermined")
        XCTAssertEqual(body["to"] as? String, "granted")
        XCTAssertEqual(body["push_token"] as? String, token)
        XCTAssertNotNil(body["event_id"])

        await rig.permission.set(.denied)                  // and later turns it off in Settings
        resign(rig)
        activate(rig)
        try await settle(rig, lifecycles: 2)
        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 2)

        resign(rig)
        activate(rig)                                       // no change: no event
        try await settle(rig)
        XCTAssertEqual(rig.transport.calls(to: lifecycle).count, 2)
    }


    func testAT3_aChangeMadeWhileTheAppWasClosedIsSeenAtTheNextLaunch() async throws {
        let backend = InMemoryKeychainBackend()
        let kc = KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: backend)
        let launch1 = try await makeRig(keychain: kc)
        await launch1.permission.set(.granted)
        activate(launch1)
        try await settle(launch1, tracks: 1)
        XCTAssertEqual(launch1.transport.calls(to: lifecycle).count, 0)
        launch1.tracker.stop()

        // The user turns notifications off in Settings; the app is relaunched.
        let launch2 = try await makeRig(keychain: kc)
        await launch2.permission.set(.denied)
        activate(launch2)
        try await settle(launch2, lifecycles: 1)

        let body = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(launch2.transport.calls(to: lifecycle).first?.request.body)) as? [String: Any])
        XCTAssertEqual(body["from"] as? String, "granted")
        XCTAssertEqual(body["to"] as? String, "denied")
    }


    func testAT4_withoutConsentNothingIsReportedOrKept() async throws {
        let rig = try await makeRig(requireConsent: true)
        await rig.permission.set(.granted)

        activate(rig)
        try await settle(rig)

        XCTAssertEqual(rig.transport.calls.count, 0)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.permissionStatus), "no permission status is kept")
        let buffered = await rig.store.consentPendingCount
        XCTAssertEqual(buffered, 0, "and nothing waits to be sent later, out of date")
    }

    func testAT4b_aDisabledSdkReportsNothing() async throws {
        let rig = try await makeRig()
        await rig.store.setSDKDisabled(true)
        activate(rig)
        try await settle(rig)
        XCTAssertEqual(rig.transport.calls.count, 0)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.permissionStatus))

        await rig.store.setSDKDisabled(false)               // enableSDK()
        resign(rig)
        activate(rig)
        try await settle(rig, tracks: 1)
        XCTAssertEqual(try events(rig).count, 1)
    }


    func testAT5_anAppThatStartsWhileActiveReportsThatActivationOnce() async throws {
        let rig = try await makeRig(active: true)
        try await settle(rig, tracks: 1)
        XCTAssertEqual(try events(rig).count, 1)

        activate(rig)                                       // the activation notification of the same moment
        try await settle(rig)
        XCTAssertEqual(try events(rig).count, 1, "not twice")
    }


    func testAT6_aStoppedTrackerIsSilentAndStartIsIdempotent() async throws {
        let rig = try await makeRig()
        rig.tracker.start()                                 // a second start adds no second observer
        activate(rig)
        try await settle(rig, tracks: 1)
        XCTAssertEqual(try events(rig).count, 1)

        rig.tracker.stop()
        resign(rig)
        activate(rig)
        try await settle(rig)
        XCTAssertEqual(try events(rig).count, 1, "stopped: no event")
    }

    func testAT6b_theRunningSdkStartsTheTrackerOnlyWhenAutoTrackIsOn() throws {
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil }
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend())
        XCTAssertNotNil(EspressoNotify.runtime?.autoTracker, "autoTrack defaults to on")

        EspressoNotify.runtime = nil
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123", autoTrack: false),
                                      keychainBackend: InMemoryKeychainBackend())
        XCTAssertNil(EspressoNotify.runtime?.autoTracker)
    }

    func testAT6c_theRunningSdkReportsOnTheRealLifecycleNotification() async throws {
        WireStub.reset()
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil; WireStub.reset() }
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend(),
                                      sessionConfiguration: WireStub.sessionConfiguration)
        await EspressoNotify.runtime!.store.setLastToken(token)

        NotificationCenter.default.post(name: AutoTracker.didBecomeActive, object: nil)
        for _ in 0..<300 where WireStub.hits(to: track).isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }

        let body = try XCTUnwrap(WireStub.hits(to: track).first?.json)
        XCTAssertEqual(body["event"] as? String, "app_opened")

        // A replaced runtime stops reporting: no observer is left behind.
        EspressoNotify.runtime = nil
        WireStub.reset()
        NotificationCenter.default.post(name: AutoTracker.didBecomeActive, object: nil)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(WireStub.allHits.count, 0)
    }
}

// feature: tracking.auto-track
