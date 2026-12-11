// A switch of user fails closed, and nothing the previous user left
// pending is ever sent under the new one.
//
//   - a switch that works: one identify, no unregister; an entry refused in the flush is deleted before the
//     identify goes out; an event tracked during the identify stays and goes after it, never during.
//   - identify fails (5xx on every try, 403, metadata refused before any request): one unregister of the stored
//     token, the identify error unchanged, the previous user gone, lifecycle from them to none.
//   - an unregister answered 404 token_not_found releases the token like a 200.
//   - identify and unregister both fail: the mark holds the push token only, in the app's Keychain, and a new
//     process that calls nothing sends one unregister.
//   - with a mark set, the next identify sends the attempt first and goes on when it fails.
//   - what clears the mark and what keeps it.
//   - nothing tries again on its own.
//   - with no push token the previous user is cleared and nothing is marked.
//   - an identify whose answer is lost: the next attempt sends only the unregister.
//   - a process killed during a switch: what the next initialization does with each state it can find.
//   - a new event with the bytes of one that is leaving is not dropped as a duplicate.
//   - register with another user is a switch too; with no user or the same one it is not.
//   - a switch refused by consent or by a disabled SDK fails closed at once.
//   - the App Group entries of the extension, and the events still waiting for a token.
//   - nothing is added to a queued event, and nothing about the mark reaches the App Group.

// feature: identity.identify
// feature: identity.logout

import XCTest
@testable import EspressoNotify

private let switchToken = "apns-token-switch"
private let userA = "user-1001"
private let userB = "user-2002"
private let identityJWT = "jwt.identity.a"
private let track = "/v1/notifications/track"
private let batch = "/v1/notifications/track/batch"
private let lifecycle = "/v1/devices/lifecycle"
private let identifyPath = "/v1/devices/identify"
private let unregisterPath = "/v1/devices/unregister"
private let registerPath = "/v1/devices/register"
private let markKey = "espresso.unlinkPending"

private func event(_ name: String) -> Data {
    Data("{\"event\":\"custom\",\"event_name\":\"\(name)\",\"push_token\":\"\(switchToken)\"}".utf8)
}

private func body(_ call: ScriptedTransport.Call) -> String {
    String(decoding: call.request.body ?? Data(), as: UTF8.self)
}

private func marked(_ backend: InMemoryKeychainBackend, service: String) -> [String] {
    guard let stored = backend.read(service: service, accessGroup: nil, key: markKey),
          let tokens = try? JSONDecoder().decode([String].self, from: Data(stored.utf8)) else { return [] }
    return tokens
}

private struct Rig {
    let transport: ScriptedTransport
    let store: EspressoStore
    let devices: EspressoNotifyDevices
    let backend: InMemoryKeychainBackend
    let keychain: KeychainStore
    let service: String
    let container: URL

    var mark: [String] { marked(backend, service: service) }

    var unregisteredTokens: [String] {
        transport.calls(to: unregisterPath).compactMap { (try? transport.body(of: $0))?["pushToken"] as? String }
    }

    func queued() async -> String {
        await store.queue.map { String(decoding: $0.body, as: UTF8.self) }.joined(separator: "\n")
    }

    /// Everything sent from the call at `start` on.
    func sent(from start: Int = 0) -> String {
        transport.calls.dropFirst(start).map { body($0) }.joined(separator: "\n")
    }

    /// The identity events sent or still queued, as "from>to".
    func identityEvents() async -> [String] {
        await store.flush(.force)
        return transport.calls(to: lifecycle).compactMap { call -> String? in
            guard let sent = try? transport.body(of: call), sent["kind"] as? String == "identity" else { return nil }
            return "\(sent["from"] as? String ?? "")>\(sent["to"] as? String ?? "")"
        }
    }
}

final class FailClosedSwitchTests: XCTestCase {

    override func setUp() {
        super.setUp()
        WireStub.reset()
        EspressoNotify.runtime = nil
        UnlinkStartUp.arm()
    }

    override func tearDown() {
        WireStub.reset()
        EspressoNotify.runtime = nil
        EspressoLog.sink = nil
        EspressoLog.level = .error
        UnlinkStartUp.arm()
        super.tearDown()
    }

    private func makeRig(
        user: String? = userA,
        token: String? = switchToken,
        accessGroup: String? = nil,
        requireConsent: Bool = false,
        tries: Int = 3
    ) async throws -> Rig {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_failclosed_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: container) }
        let backend = InMemoryKeychainBackend()
        let service = "com.espresso.switch.test.\(UUID().uuidString)"
        let keychain = KeychainStore(service: service, accessGroup: accessGroup, backend: backend)
        if let token { keychain.set(token, forKey: KeychainStore.Keys.pushToken) }
        if let user {
            keychain.set(user, forKey: KeychainStore.Keys.identity)
            keychain.set(identityJWT, forKey: KeychainStore.Keys.identityToken)
        }
        let transport = ScriptedTransport()
        let store = EspressoStore(
            transport: transport, container: container, requireConsent: requireConsent, keychainStore: keychain,
            retrySleep: { _ in try? await Task.sleep(nanoseconds: 60_000_000_000) },
            batchesTrackEvents: true, spreadWindow: 30)
        let devices = EspressoNotifyDevices(
            transport: transport, store: store,
            deviceInfo: DeviceInfo(deviceId: "device-0001", appVersion: "1.0.0", osVersion: "18.0",
                                   timezone: "America/Sao_Paulo", locale: "pt-BR"),
            lifecycleTracker: LifecycleTracker(store: store),
            keychainStore: keychain,
            retry: RetryPolicy(maxAttempts: tries, sleep: { _ in }, random: { 0 }),
            identityTokens: IdentityTokenRenewal.make(provider: nil, store: store, keychainStore: keychain))
        return Rig(transport: transport, store: store, devices: devices, backend: backend, keychain: keychain,
                   service: service, container: container)
    }

    private func queueRefused(_ name: String, in rig: Rig) async {
        rig.transport.script(track, [httpFailure(503, path: track)])
        await rig.store.enqueue(endpoint: track, body: event(name), spread: true)
    }

    private func assertSignedOut(_ rig: Rig, file: StaticString = #filePath, line: UInt = #line) async {
        let user = await rig.store.externalId
        let proof = await rig.store.identityToken
        XCTAssertNil(user, "the previous user left the store", file: file, line: line)
        XCTAssertNil(proof, "and so did their identity token", file: file, line: line)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identity), file: file, line: line)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identityToken), file: file, line: line)
    }

    private func failure(_ run: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async -> Error? {
        do {
            try await run()
            XCTFail("expected an error", file: file, line: line)
            return nil
        } catch {
            return error
        }
    }

    private func status(of error: Error?) -> (Int, String?)? {
        if case EspressoNotifyError.http(let status, let code, _, _)? = error as? EspressoNotifyError { return (status, code) }
        return nil
    }

    private func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                            _ condition: @Sendable () async -> Bool) async {
        for _ in 0..<500 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("never happened: \(what)", file: file, line: line)
    }


    func testFS1_aSwitchThatWorksDeletesWhatCouldNotBeSentAndKeepsWhatComesDuringIt() async throws {
        let rig = try await makeRig()
        await queueRefused("order.before", in: rig)
        let atIdentify = LockedValue<(queue: String, sent: Int)>(("", 0))
        let duringIdentify = LockedValue<String>("")
        rig.transport.whileAnswering(identifyPath) {
            let queue = await rig.queued()
            let sent = rig.transport.calls.count
            atIdentify.withLock { $0 = (queue, sent) }
            EventTracker(store: rig.store).trackCustomEvent("order.during")
            await rig.store.pendingWrites.wait()
            await rig.store.flush(.force)
            let later = rig.sent(from: sent)
            duringIdentify.withLock { $0 = later }
        }

        try await rig.devices.identify(externalId: userB)

        XCTAssertFalse(atIdentify.withLock { $0.queue }.contains("order.before"), "deleted before the identify goes out")
        XCTAssertEqual(duringIdentify.withLock { $0 }, "", "nothing is sent while the switch is in flight")
        XCTAssertEqual(rig.transport.calls(to: identifyPath).count, 1)
        XCTAssertTrue(rig.transport.calls(to: unregisterPath).isEmpty)
        await rig.store.flush(.force)
        let after = rig.sent(from: atIdentify.withLock { $0.sent })
        XCTAssertTrue(after.contains("order.during"), "the event of the switch goes after it")
        XCTAssertFalse(after.contains("order.before"), "the previous user's event is never sent again")
        let user = await rig.store.externalId
        XCTAssertEqual(user, userB)
        XCTAssertEqual(rig.mark, [], "a switch that works leaves no mark")
        let events = await rig.identityEvents()
        XCTAssertEqual(events, ["\(userA)>\(userB)"])
    }


    func testFS2_aFailedSwitchSignsThePreviousUserOutAndUnregistersOnce() async throws {
        let cases: [(name: String, replies: [Result<Int, Error>], metadata: Bool, identifies: Int)] = [
            ("500 on every try", Array(repeating: httpFailure(500, path: identifyPath), count: 3), false, 3),
            ("403", [httpFailure(403, code: "identity_verification_failed", path: identifyPath)], false, 1),
            ("metadata refused", [], true, 0),
        ]
        for item in cases {
            let rig = try await makeRig()
            await queueRefused("order.before", in: rig)
            rig.transport.script(identifyPath, item.replies)
            let large: [String: Any]? = item.metadata ? ["note": String(repeating: "x", count: 4097)] : nil

            let error: Error?
            do {
                try await rig.devices.identify(externalId: userB, metadata: large)
                error = nil
                XCTFail("\(item.name): expected the error of identify")
            } catch let thrown {
                error = thrown
            }

            if item.metadata {
                guard case .invalidArgument? = error as? EspressoNotifyError else {
                    return XCTFail("\(item.name): \(String(describing: error))")
                }
            } else {
                XCTAssertEqual(status(of: error)?.0, item.identifies == 3 ? 500 : 403, item.name)
            }
            XCTAssertEqual(rig.transport.calls(to: identifyPath).count, item.identifies, item.name)
            XCTAssertEqual(rig.unregisteredTokens, [switchToken], "\(item.name): one unregister of the stored token")
            await assertSignedOut(rig)
            let queue = await rig.queued()
            XCTAssertFalse(queue.contains("order.before"), "\(item.name): the entry stays deleted")
            XCTAssertEqual(rig.mark, [], "\(item.name): released")
            let events = await rig.identityEvents()
            XCTAssertEqual(events, ["\(userA)>"], item.name)
        }
    }

    func testFS2b_anUnknownTokenCountsAsReleased() async throws {
        let rig = try await makeRig()
        rig.transport.script(identifyPath, [httpFailure(400, path: identifyPath)])
        rig.transport.script(unregisterPath, [httpFailure(404, code: "token_not_found", path: unregisterPath)])

        let error = await failure { try await rig.devices.identify(externalId: userB) }

        XCTAssertEqual(status(of: error)?.0, 400, "the identify error, not the unregister's")
        XCTAssertEqual(rig.mark, [])
        let events = await rig.identityEvents()
        XCTAssertEqual(events, ["\(userA)>"])
    }

    func testFS2c_anyOtherAnswerToTheUnregisterKeepsTheMarkAndWarnsOnce() async throws {
        for (name, reply) in [("500", httpFailure(500, path: unregisterPath)),
                              ("404 with no code", httpFailure(404, path: unregisterPath))] {
            let rig = try await makeRig()
            rig.transport.script(identifyPath, [httpFailure(403, path: identifyPath)])
            rig.transport.script(unregisterPath, [reply])
            let warnings = LockedValue<[String]>([])
            EspressoLog.level = .warn
            EspressoLog.sink = { level, text in if level == .warn { warnings.withLock { $0.append(text) } } }

            let error = await failure { try await rig.devices.identify(externalId: userB) }

            EspressoLog.sink = nil
            XCTAssertEqual(status(of: error)?.0, 403, name)
            XCTAssertEqual(rig.mark, [switchToken], name)
            let lines = warnings.withLock { $0 }.filter { $0.contains("unlink_not_confirmed") }
            XCTAssertEqual(lines.count, 1, "\(name): one warning")
            XCTAssertFalse(lines.joined().contains(switchToken) || lines.joined().contains(userA), "a fixed text")
            await assertSignedOut(rig)
            let events = await rig.identityEvents()
            XCTAssertEqual(events, [], "\(name): no event of a release the server did not confirm")
        }
    }

    // MARK: - The running SDK: a failed switch and a new process

    private let runtimeService = "com.espressonotify.sdk"

    private func seededBackend(user: String? = userA, mark: [String] = []) -> InMemoryKeychainBackend {
        let backend = InMemoryKeychainBackend()
        func put(_ value: String, _ key: String) {
            backend.write(value, service: runtimeService, accessGroup: nil, key: key)
        }
        put(switchToken, KeychainStore.Keys.pushToken)
        if let user { put(user, KeychainStore.Keys.identity) }
        if !mark.isEmpty, let data = try? JSONEncoder().encode(mark) { put(String(decoding: data, as: UTF8.self), markKey) }
        return backend
    }

    private func start(_ backend: InMemoryKeychainBackend, requireConsent: Bool = false) throws {
        try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_switch", autoTrack: false, requireConsent: requireConsent),
            keychainBackend: backend, sessionConfiguration: WireStub.sessionConfiguration)
    }

    /// The process dies: nothing of the running SDK is torn down in order.
    private func kill() {
        EspressoNotify.runtime = nil
        UnlinkStartUp.arm()
        WireStub.reset()
    }

    private func sentOnTheWire(_ text: String) -> Bool {
        WireStub.allHits.contains { String(decoding: $0.body ?? Data(), as: UTF8.self).contains(text) }
    }

    func testFS3_whenBothFailANewProcessSendsOneUnregisterWithNoCallOfTheApp() async throws {
        let backend = seededBackend()
        try start(backend)
        WireStub.script(identifyPath, [.status(403)])
        WireStub.script(unregisterPath, [.offline])
        WireStub.script(track, Array(repeating: .offline, count: 4))
        WireStub.script(batch, Array(repeating: .offline, count: 4))
        let marker = "order.\(UUID().uuidString)"
        EspressoNotify.trackEvent(marker)

        _ = await failure { try await EspressoNotify.devices.identify(externalId: userB) }

        XCTAssertEqual(marked(backend, service: runtimeService), [switchToken])
        let stored = try XCTUnwrap(backend.read(service: runtimeService, accessGroup: nil, key: markKey))
        XCTAssertFalse(stored.contains(userA) || stored.contains(userB), "no user id in the mark: \(stored)")
        let store = try XCTUnwrap(EspressoNotify.runtime).store
        let queue = await store.queue.map { String(decoding: $0.body, as: UTF8.self) }.joined()
        XCTAssertFalse(queue.contains(marker), "the queue holds nothing of the previous user")

        kill()
        try start(backend)

        await eventually("the unregister of the new process") { !WireStub.hits(to: unregisterPath).isEmpty }
        await eventually("the mark is cleared") { marked(backend, service: "com.espressonotify.sdk").isEmpty }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(WireStub.hits(to: unregisterPath).count, 1)
        XCTAssertEqual(WireStub.hits(to: unregisterPath).first?.json?["pushToken"] as? String, switchToken)
        XCTAssertTrue(WireStub.hits(to: identifyPath).isEmpty)
        XCTAssertFalse(sentOnTheWire(marker), "an attempt never sends an entry")
    }

    func testFS3b_theAttemptOfANewProcessGoesBeforeAnIdentifyCalledAtOnce() async throws {
        let backend = seededBackend(user: nil, mark: [switchToken])
        try start(backend)

        try await EspressoNotify.devices.identify(externalId: userB)

        let calls = WireStub.allHits.map(\.path).filter { $0 == unregisterPath || $0 == identifyPath }
        XCTAssertEqual(calls, [unregisterPath, identifyPath])
        XCTAssertEqual(marked(backend, service: runtimeService), [])
    }


    func testFS4_theAttemptGoesBeforeTheNextIdentifyWhichGoesOnWhenItFails() async throws {
        let rig = try await makeRig(user: nil)
        rig.keychain.appOnly().set("[\"\(switchToken)\"]", forKey: markKey)
        rig.transport.script(unregisterPath, [httpFailure(500, path: unregisterPath)])

        try await rig.devices.identify(externalId: userA)

        XCTAssertEqual(rig.transport.paths.filter { $0 != lifecycle }, [unregisterPath, identifyPath])
        let user = await rig.store.externalId
        XCTAssertEqual(user, userA)
        XCTAssertEqual(rig.mark, [], "the identify linked that token: nothing is left to release")

        // With an attempt that works, nothing of an earlier user goes with it.
        let next = try await makeRig(user: nil)
        next.keychain.appOnly().set("[\"apns-token-older\"]", forKey: markKey)
        try await next.devices.identify(externalId: userA)
        XCTAssertEqual(next.transport.paths.filter { $0 != lifecycle }, [unregisterPath, identifyPath])
        XCTAssertEqual(next.unregisteredTokens, ["apns-token-older"])
        XCTAssertEqual(next.mark, [])
    }


    private let older = "apns-token-older"

    private func markOlder(_ rig: Rig) {
        rig.keychain.appOnly().set("[\"\(older)\"]", forKey: markKey)
    }

    func testFS5_aLogoutOrAReleaseOfTheMarkedTokenClearsIt() async throws {
        for (name, reply) in [("200", Result<Int, Error>.success(200)),
                              ("404 token_not_found", httpFailure(404, code: "token_not_found", path: unregisterPath))] {
            for release in [false, true] {
                let rig = try await makeRig()
                markOlder(rig)
                rig.transport.script(unregisterPath, [reply])
                if release {
                    try? await rig.devices.releaseToken(older)
                } else {
                    try? await rig.devices.unregister(token: older)
                }
                XCTAssertEqual(rig.mark, [], "\(name), release \(release)")
            }
        }
    }

    func testFS5b_aFailedLogoutKeepsTheMark() async throws {
        let rig = try await makeRig()
        markOlder(rig)
        rig.transport.script(unregisterPath, [httpFailure(500, path: unregisterPath)])
        _ = await failure { try await rig.devices.unregister(token: older) }
        XCTAssertEqual(rig.mark, [older])
    }

    func testFS5c_aConfirmedEraseClearsTheMarkAndAnUnconfirmedOneKeepsIt() async throws {
        for (name, reply, left) in [("forgetDevice 204", WireStub.Reply.status(204), 0),
                                    ("wipe 204", .status(204), 0),
                                    ("wipe 500", .status(500), 1)] {
            WireStub.reset()
            UnlinkStartUp.arm()
            let backend = seededBackend(user: nil, mark: [older])
            WireStub.script(unregisterPath, [.status(500)])
            try start(backend)
            let runtime = try XCTUnwrap(EspressoNotify.runtime)
            await eventually("the start-up attempt") { !WireStub.hits(to: unregisterPath).isEmpty }
            await runtime.devices.settleUnlinkStartUp()
            WireStub.script("/v1/devices", [reply])

            if name.hasPrefix("forget") {
                try await EspressoNotify.forgetDevice()
            } else {
                EspressoNotify.wipeLocalData()
                await runtime.devices.eraseGate.settled()
            }

            XCTAssertEqual(marked(backend, service: runtimeService).count, left, name)
            EspressoNotify.runtime = nil
        }
    }

    func testFS5d_destroyConsentWithdrawnAndDisableKeepTheMark() async throws {
        let backend = seededBackend(user: nil, mark: [older])
        WireStub.script(unregisterPath, [.status(500)])
        try start(backend)
        let runtime = try XCTUnwrap(EspressoNotify.runtime)
        await eventually("the start-up attempt") { !WireStub.hits(to: unregisterPath).isEmpty }
        await runtime.devices.settleUnlinkStartUp()

        await EspressoNotify.setConsentGiven(false)
        XCTAssertEqual(marked(backend, service: runtimeService), [older])
        await EspressoNotify.disableSDK()
        XCTAssertEqual(marked(backend, service: runtimeService), [older])
        await EspressoNotify.destroy()
        XCTAssertEqual(marked(backend, service: runtimeService), [older])
    }

    func testFS5e_aRegisterThatLinksAUserEndsTheMarkOfItsTokenAndAnAnonymousOneKeepsIt() async throws {
        let rig = try await makeRig(user: nil)
        rig.keychain.appOnly().set("[\"\(switchToken)\"]", forKey: markKey)
        try await rig.devices.register(token: switchToken)
        XCTAssertEqual(rig.mark, [switchToken])
        XCTAssertTrue(rig.unregisteredTokens.isEmpty, "an anonymous register sends no attempt")
        try await rig.devices.register(token: switchToken, user: EspressoNotifyUserTraits(externalId: userA))
        XCTAssertEqual(rig.mark, [])
    }


    func testFS6_nothingTriesAgainOnItsOwn() async throws {
        let rig = try await makeRig()
        rig.transport.script(identifyPath, [httpFailure(403, path: identifyPath)])
        rig.transport.script(unregisterPath, [httpFailure(500, path: unregisterPath)])
        _ = await failure { try await rig.devices.identify(externalId: userB) }

        await rig.store.enqueue(endpoint: track, body: event("order.after"))
        await rig.store.flush(.force)
        await rig.store.launch()
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(rig.transport.calls(to: unregisterPath).count, 1, "the attempt of the failed switch only")
        XCTAssertEqual(rig.mark, [switchToken])
    }

    func testFS7_withNoPushTokenTheUserIsClearedAndNothingIsMarked() async throws {
        let rig = try await makeRig(token: nil)
        await rig.store.enqueue(endpoint: track, body: event("order.before"), triggerFlush: false, spread: true)
        rig.transport.script(track, [httpFailure(503, path: track)])
        rig.transport.script(identifyPath, [httpFailure(400, path: identifyPath)])

        _ = await failure { try await rig.devices.identify(externalId: userB) }

        await assertSignedOut(rig)
        XCTAssertEqual(rig.mark, [])
        XCTAssertTrue(rig.transport.calls(to: unregisterPath).isEmpty)
        let queue = await rig.queued()
        XCTAssertFalse(queue.contains("order.before"))
    }


    func testFS8_afterALostAnswerTheNextAttemptSendsOnlyTheUnregister() async throws {
        let rig = try await makeRig()
        await queueRefused("order.before", in: rig)
        let lost = Result<Int, Error>.failure(EspressoNotifyError.transport(URLError(.networkConnectionLost)))
        rig.transport.script(identifyPath, [lost, lost, lost])
        rig.transport.script(unregisterPath, [lost])
        _ = await failure { try await rig.devices.identify(externalId: userB) }
        XCTAssertEqual(rig.mark, [switchToken])
        let before = rig.transport.calls.count

        try await rig.devices.identify(externalId: userB)

        XCTAssertEqual(Array(rig.transport.paths.dropFirst(before).filter { $0 != lifecycle }), [unregisterPath, identifyPath])
        XCTAssertFalse(rig.sent(from: before).contains("order.before"))
        XCTAssertEqual(rig.mark, [])
    }


    func testFS9_aProcessKilledAfterTheMarkSignsTheUserOutAtTheNextStart() async throws {
        for user in [userA, nil] as [String?] {
            kill()
            // Killed with the identify on its way (the user still stored), or after the user was cleared.
            let backend = seededBackend(user: user, mark: [switchToken])

            try start(backend)

            let store = try XCTUnwrap(EspressoNotify.runtime).store
            let restored = await store.externalId
            XCTAssertNil(restored, "the mark names the stored token: nobody is left signed in")
            XCTAssertNil(backend.read(service: runtimeService, accessGroup: nil, key: KeychainStore.Keys.identity))
            await eventually("the unregister") { marked(backend, service: "com.espressonotify.sdk").isEmpty }
            XCTAssertEqual(WireStub.hits(to: unregisterPath).count, 1)
        }
    }

    func testFS9b_aProcessKilledBeforeTheMarkKeepsTheUserAndAMarkOfAnOlderTokenSignsNobodyOut() async throws {
        for mark in [[], ["apns-token-older"]] as [[String]] {
            kill()
            let backend = seededBackend(mark: mark)

            try start(backend)

            let runtime = try XCTUnwrap(EspressoNotify.runtime)
            await runtime.devices.settleUnlinkStartUp()
            let restored = await runtime.store.externalId
            XCTAssertEqual(restored, userA, "\(mark)")
            XCTAssertEqual(WireStub.hits(to: unregisterPath).count, mark.count, "\(mark)")
        }
    }


    func testFS10_aNewEventWithTheBytesOfOneThatIsLeavingIsKeptAndSentAfterTheSwitch() async throws {
        let rig = try await makeRig()
        await queueRefused("app_opened", in: rig)
        rig.transport.whileAnswering(track) {
            await rig.store.enqueue(endpoint: track, body: event("app_opened"))
        }
        let atIdentify = LockedValue<Int>(0)
        rig.transport.whileAnswering(identifyPath) {
            let sent = rig.transport.calls.count
            atIdentify.withLock { $0 = sent }
        }

        try await rig.devices.identify(externalId: userB)

        await rig.store.flush(.force)
        XCTAssertTrue(rig.sent(from: atIdentify.withLock { $0 }).contains("app_opened"), "\(rig.transport.paths)")
    }


    func testFS11_aRegisterWithAnotherUserFlushesFirstAndFailsClosed() async throws {
        let rig = try await makeRig()
        await queueRefused("order.before", in: rig)
        rig.transport.script(registerPath, Array(repeating: httpFailure(500, path: registerPath), count: 3))

        let error = await failure {
            try await rig.devices.register(token: switchToken, user: EspressoNotifyUserTraits(externalId: userB))
        }

        XCTAssertEqual(status(of: error)?.0, 500)
        XCTAssertLessThan(try XCTUnwrap(rig.transport.paths.firstIndex(of: track)),
                          try XCTUnwrap(rig.transport.paths.firstIndex(of: registerPath)))
        XCTAssertEqual(rig.unregisteredTokens, [switchToken])
        await assertSignedOut(rig)
        let queue = await rig.queued()
        XCTAssertFalse(queue.contains("order.before"))
    }

    func testFS11b_aRegisterWithAnotherUserThatWorksDeletesTheEntryBeforeItGoesOut() async throws {
        let rig = try await makeRig()
        await queueRefused("order.before", in: rig)
        let queueAtRegister = LockedValue<String>("order.before")
        rig.transport.whileAnswering(registerPath) {
            let queue = await rig.queued()
            queueAtRegister.withLock { $0 = queue }
        }

        try await rig.devices.register(token: switchToken, user: EspressoNotifyUserTraits(externalId: userB))

        XCTAssertFalse(queueAtRegister.withLock { $0 }.contains("order.before"))
        let user = await rig.store.externalId
        XCTAssertEqual(user, userB)
        XCTAssertEqual(rig.mark, [])
        XCTAssertTrue(rig.unregisteredTokens.isEmpty)
        let events = await rig.identityEvents()
        XCTAssertEqual(events, ["\(userA)>\(userB)"])
    }

    func testFS11c_aRegisterWithNoUserOrTheSameUserIsNoSwitch() async throws {
        for user in [nil, userA] as [String?] {
            let rig = try await makeRig()
            await rig.store.enqueue(endpoint: track, body: event("order.before"), triggerFlush: false, spread: true)
            rig.transport.script(registerPath, [httpFailure(400, path: registerPath)])

            _ = await failure {
                try await rig.devices.register(token: switchToken,
                                               user: user.map { EspressoNotifyUserTraits(externalId: $0) })
            }

            XCTAssertEqual(rig.transport.paths, [registerPath], "\(user ?? "no user")")
            let stored = await rig.store.externalId
            XCTAssertEqual(stored, userA)
            let queue = await rig.queued()
            XCTAssertTrue(queue.contains("order.before"))
        }
    }

    func testFS11d_aFailedSwitchOnANewTokenMarksBothAndUnregistersTheOneItSent() async throws {
        let rig = try await makeRig()
        let fresh = "apns-token-fresh"
        rig.transport.script(registerPath, [httpFailure(400, path: registerPath)])
        rig.transport.script(unregisterPath, [httpFailure(500, path: unregisterPath)])

        _ = await failure {
            try await rig.devices.register(token: fresh, user: EspressoNotifyUserTraits(externalId: userB))
        }

        XCTAssertEqual(rig.unregisteredTokens, [fresh])
        XCTAssertEqual(rig.mark, [switchToken, fresh])
        try await rig.devices.identify(externalId: userB)
        XCTAssertEqual(rig.unregisteredTokens, [fresh, switchToken, fresh], "the next identify releases each one")
        XCTAssertEqual(rig.mark, [])
    }

    // MARK: - The running SDK: a switch refused, the extension entries and the queue

    func testFS12_aSwitchRefusedForConsentDeletesThePreviousUsersEntriesAndUnregistersOnceConsentIsBack() async throws {
        let backend = seededBackend()
        backend.write("1", service: runtimeService, accessGroup: nil, key: KeychainStore.Keys.consentGiven)
        try start(backend, requireConsent: true)
        let runtime = try XCTUnwrap(EspressoNotify.runtime)
        await EspressoNotify.setConsentGiven(false)
        let marker = "order.\(UUID().uuidString)"
        let permission = "denied-\(UUID().uuidString)"
        EspressoNotify.trackEvent(marker)
        await runtime.store.pendingWrites.wait()
        await LifecycleTracker(store: runtime.store).recordLifecycle(kind: "permission", old: "granted", new: permission)
        WireStub.reset()

        let error = await failure { try await EspressoNotify.devices.identify(externalId: userB) }

        guard case .consentRequired? = error as? EspressoNotifyError else { return XCTFail(String(describing: error)) }
        XCTAssertEqual(WireStub.allHits.count, 0, "nothing is sent without consent")
        XCTAssertEqual(marked(backend, service: runtimeService), [switchToken])
        XCTAssertNil(backend.read(service: runtimeService, accessGroup: nil, key: KeychainStore.Keys.identity))
        let user = await runtime.store.externalId
        XCTAssertNil(user)

        await EspressoNotify.setConsentGiven(true)

        await eventually("the unregister once consent is back") { marked(backend, service: "com.espressonotify.sdk").isEmpty }
        await runtime.store.flush(.force)
        XCTAssertEqual(WireStub.hits(to: unregisterPath).count, 1)
        XCTAssertFalse(sentOnTheWire(marker), "the buffered track of the previous user is never sent")
        XCTAssertFalse(sentOnTheWire(permission), "nor the buffered lifecycle event")
    }

    func testFS12b_aSwitchRefusedByADisabledSDKFailsClosedWithNoFlush() async throws {
        let rig = try await makeRig()
        await rig.store.enqueue(endpoint: track, body: event("order.before"), triggerFlush: false, spread: true)
        await rig.store.setSDKDisabled(true)

        let error = await failure { try await rig.devices.identify(externalId: userB) }

        guard case .sdkDisabled? = error as? EspressoNotifyError else { return XCTFail(String(describing: error)) }
        XCTAssertEqual(rig.transport.calls.count, 0)
        await assertSignedOut(rig)
        XCTAssertEqual(rig.mark, [switchToken])
        let queue = await rig.queued()
        XCTAssertFalse(queue.contains("order.before"), "deleted at once")
    }

    func testFS12c_aRegisterOfAnotherUserRefusedForConsentFailsClosedToo() async throws {
        let rig = try await makeRig(requireConsent: true)
        await rig.store.setConsentGiven(false, keychainStore: rig.keychain)
        await rig.store.enqueue(endpoint: track, body: event("order.before"))

        let error = await failure {
            try await rig.devices.register(token: switchToken, user: EspressoNotifyUserTraits(externalId: userB),
                                           metadata: ["note": String(repeating: "x", count: 4097)])
        }

        guard case .consentRequired? = error as? EspressoNotifyError else { return XCTFail(String(describing: error)) }
        await assertSignedOut(rig)
        XCTAssertEqual(rig.mark, [switchToken])
        await rig.store.setConsentGiven(true, keychainStore: rig.keychain)
        await rig.store.flush(.force)
        XCTAssertFalse(rig.sent().contains("order.before"))
    }


    func testFS13_theExtensionEntriesOfBeforeTheSwitchAreDeletedAndALaterOneIsKept() async throws {
        let rig = try await makeRig(accessGroup: "group.example.switch")
        let file = await rig.store.extensionQueueURL
        NSEQueue.append(NSEQueue.Entry(endpoint: track, body: event("nse.before")), to: file)
        rig.transport.script(track, [httpFailure(503, path: track)])
        rig.transport.whileAnswering(track) {
            NSEQueue.append(NSEQueue.Entry(endpoint: track, body: event("nse.after")), to: file)
        }

        try await rig.devices.identify(externalId: userB)

        XCTAssertTrue(body(try rig.transport.call(track)).contains("nse.before"), "merged and sent in the flush")
        let queue = await rig.queued()
        XCTAssertFalse(queue.contains("nse.before"), "and deleted when the server did not take it")
        let left = NSEQueue.entries(in: file).map { String(decoding: $0.body, as: UTF8.self) }
        XCTAssertFalse(left.joined().contains("nse.before"))
        XCTAssertTrue(left.joined().contains("nse.after") || queue.contains("nse.after"), "written after the start: kept")
    }

    func testFS13b_anEventStillWaitingForATokenIsNeverSentUnderTheNewUser() async throws {
        let rig = try await makeRig(token: nil)
        await rig.store.enqueueWhenTokenKnown(endpoint: track, make: { _ in event("awaiting.before") })

        try await rig.devices.register(token: switchToken, user: EspressoNotifyUserTraits(externalId: userB))

        await rig.store.flush(.force)
        XCTAssertFalse(rig.sent().contains("awaiting.before"), "\(rig.transport.paths)")
        let queue = await rig.queued()
        XCTAssertFalse(queue.contains("awaiting.before"))
    }


    func testFS14_aQueuedEventGainsNoFieldAndTheMarkStaysOutOfTheAppGroup() async throws {
        let entry = QueuedEvent(id: UUID(), endpoint: track, body: Data(), method: "POST", attempt: 0, createdAt: Date())
        XCTAssertEqual(Mirror(reflecting: entry).children.compactMap(\.label),
                       ["id", "endpoint", "body", "method", "attempt", "createdAt", "notBefore", "spreadUntil"])

        let group = "group.example.switch"
        let rig = try await makeRig(accessGroup: group)
        rig.transport.script(identifyPath, [httpFailure(403, path: identifyPath)])
        rig.transport.script(unregisterPath, [httpFailure(500, path: unregisterPath)])
        _ = await failure { try await rig.devices.identify(externalId: userB) }

        XCTAssertEqual(rig.mark, [switchToken], "an item of the app")
        XCTAssertNil(rig.backend.read(service: rig.service, accessGroup: group, key: markKey), "not of the App Group")
        for name in try FileManager.default.contentsOfDirectory(atPath: rig.container.path) {
            let data = (try? Data(contentsOf: rig.container.appendingPathComponent(name))) ?? Data()
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("unlink"), name)
        }
    }
}
