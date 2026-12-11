// Switching users takes one identify call, and what the previous user left pending is sent first,
// while the server still links the token to them.
//
//   - events still waiting in the queue go before the identify of another user, with the old token and no
//     trace of the new user; one identify, no unregister; then the identity event from the old to the new user.
//   - an event tracked right before the switch (not written to the queue yet) goes before it too.
//   - what the Notification Service Extension left goes before it too.
//   - an event the server cannot take is deleted, never sent under the new user, and the switch goes on
//   - the first identify and the same user again send nothing early.
//   - the pending events go before an identify that then fails, too.
//   - the forced flush of a switch is not lost when it joins a flush that has not started its first pass.

// feature: identity.identify

import XCTest
@testable import EspressoNotify

final class IdentitySwitchTests: XCTestCase {

    private let token = "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0c1d2e3f4a5b6c7d8e9f0a1b2"
    private let track = "/v1/notifications/track"
    private let batch = "/v1/notifications/track/batch"
    private let identify = "/v1/devices/identify"
    private let userA = "user-1001"
    private let userB = "user-2002"

    private struct Rig {
        let transport: ScriptedTransport
        let store: EspressoStore
        let devices: EspressoNotifyDevices
    }

    private func makeRig(identifiedAs user: String?) async throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_switch_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let transport = ScriptedTransport()
        // Delivery reports wait their spread, as in the running SDK: nothing but a forced flush sends them early.
        let store = EspressoStore(transport: transport, container: dir, retrySleep: { _ in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
        }, batchesTrackEvents: true, spreadWindow: 30)
        await store.setLastToken(token)
        await store.setExternalId(user)
        let info = DeviceInfo(deviceId: "device-0001", appVersion: "1.0.0", osVersion: "18.0",
                              timezone: "America/Sao_Paulo", locale: "pt-BR")
        let devices = EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info,
                                            lifecycleTracker: LifecycleTracker(store: store))
        return Rig(transport: transport, store: store, devices: devices)
    }

    private func received(_ id: Int) -> Data {
        Data("{\"event\":\"received\",\"notification_id\":\(id),\"push_token\":\"\(token)\"}".utf8)
    }

    private func text(_ call: ScriptedTransport.Call) -> String {
        String(decoding: call.request.body ?? Data(), as: UTF8.self)
    }

    private func index(of path: String, in rig: Rig) throws -> Int {
        try XCTUnwrap(rig.transport.paths.firstIndex(of: path), "no call to \(path): \(rig.transport.paths)")
    }

    func testISW1_waitingEventsGoBeforeTheIdentifyOfAnotherUser() async throws {
        let rig = try await makeRig(identifiedAs: userA)
        await rig.store.enqueue(endpoint: track, body: received(11), spread: true)
        await rig.store.enqueue(endpoint: track, body: received(12), spread: true)

        try await rig.devices.identify(externalId: userB)

        let identifyAt = try index(of: identify, in: rig)
        let batchAt = try index(of: batch, in: rig)
        XCTAssertLessThan(batchAt, identifyAt, "the waiting events go while the token is still the previous user's")
        let sent = text(try rig.transport.call(batch))
        XCTAssertTrue(sent.contains("\"notification_id\":11") && sent.contains("\"notification_id\":12"), sent)
        for call in rig.transport.calls[..<identifyAt] {
            XCTAssertFalse(text(call).contains(userB), "nothing sent before the switch names the new user")
        }
        XCTAssertEqual(rig.transport.calls(to: identify).count, 1)
        XCTAssertTrue(rig.transport.calls(to: "/v1/devices/unregister").isEmpty, "no unregister on a switch")
        await rig.store.flush(.force)
        let lifecycle = try rig.transport.body(of: try rig.transport.call("/v1/devices/lifecycle"))
        XCTAssertEqual(lifecycle["from"] as? String, userA)
        XCTAssertEqual(lifecycle["to"] as? String, userB)
    }

    func testISW2_anEventTrackedRightBeforeTheSwitchGoesBeforeIt() async throws {
        for round in 1...25 {
            let rig = try await makeRig(identifiedAs: userA)
            let tracker = EventTracker(store: rig.store)
            tracker.trackReceived(UInt(round))
            tracker.trackConversion(notificationId: UInt(round))
            tracker.trackCustomEvent("order.completed")

            try await rig.devices.identify(externalId: userB)

            let identifyAt = try index(of: identify, in: rig)
            let before = rig.transport.calls[..<identifyAt].map { text($0) }.joined(separator: "\n")
            for event in ["\"received\"", "\"converted\"", "\"order.completed\""] {
                XCTAssertTrue(before.contains(event), "round \(round): \(event) not sent before the identify: \(rig.transport.paths)")
            }
        }
    }

    func testISW3_whatTheExtensionLeftGoesBeforeTheSwitch() async throws {
        let rig = try await makeRig(identifiedAs: userA)
        let file = await rig.store.extensionQueueURL
        NSEQueue.append(NSEQueue.Entry(endpoint: track, body: received(31)), to: file)

        try await rig.devices.identify(externalId: userB)

        let trackAt = try index(of: track, in: rig)
        XCTAssertLessThan(trackAt, try index(of: identify, in: rig))
        XCTAssertTrue(text(try rig.transport.call(track)).contains("\"notification_id\":31"))
    }

    func testISW4_anEventTheServerCannotTakeIsDeletedAndTheSwitchGoesOn() async throws {
        let rig = try await makeRig(identifiedAs: userA)
        rig.transport.script(track, [httpFailure(503, path: track)])
        await rig.store.enqueue(endpoint: track, body: received(41), spread: true)

        try await rig.devices.identify(externalId: userB)

        XCTAssertLessThan(try index(of: track, in: rig), try index(of: identify, in: rig))
        let queued = await rig.store.queue.filter { $0.body == received(41) }
        XCTAssertEqual(queued.count, 0, "nothing of the previous user is kept for a later try")
        await rig.store.flush(.force)
        XCTAssertEqual(rig.transport.calls(to: track).count, 1, "one attempt, never a second one under the new user")
        let user = await rig.store.externalId
        XCTAssertEqual(user, userB)
    }

    func testISW5_theFirstIdentifyAndTheSameUserAgainSendNothingEarly() async throws {
        for user in [nil, userA] as [String?] {
            let rig = try await makeRig(identifiedAs: user)
            await rig.store.enqueue(endpoint: track, body: received(51), spread: true)

            try await rig.devices.identify(externalId: userA)

            let identifyAt = try index(of: identify, in: rig)
            XCTAssertFalse(rig.transport.paths[..<identifyAt].contains(track),
                           "no switch (\(user ?? "anonymous")): the spread of a report is kept")
        }
    }

    func testISW6_thePendingEventsGoBeforeAnIdentifyThatFailsToo() async throws {
        let rig = try await makeRig(identifiedAs: userA)
        rig.transport.script(identify, [httpFailure(400, path: identify)])
        await rig.store.enqueue(endpoint: track, body: received(61), spread: true)

        do {
            try await rig.devices.identify(externalId: userB)
            XCTFail("expected the error of identify")
        } catch {}

        XCTAssertLessThan(try index(of: track, in: rig), try index(of: identify, in: rig))
        XCTAssertTrue(text(try rig.transport.call(track)).contains("\"notification_id\":61"))
    }

    func testISW7_aForcedFlushThatJoinsAFlushAboutToStartStillSendsEverything() async throws {
        for round in 1...20 {
            let rig = try await makeRig(identifiedAs: userA)
            await rig.store.enqueue(endpoint: track, body: received(round), triggerFlush: false, spread: true)
            await rig.store.flushThenForceBeforeItStarts()
            let left = await rig.store.queueCount
            XCTAssertEqual(left, 0, "round \(round): the forced flush was dropped")
            if left != 0 { return }
        }
    }
}

private extension EspressoStore {
    /// An ordinary flush and, before its first pass starts, a forced one: both tasks wait their turn on the actor in
    /// this order, ahead of the pass the first one creates.
    func flushThenForceBeforeItStarts() async {
        let ordinary = Task { await self.flush(.all) }
        let forced = Task { await self.flush(.force) }
        await ordinary.value
        await forced.value
    }
}
