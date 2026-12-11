// The identity token store and its single renewal.
//
//   - a call answered 401 identity_token_expired: ONE provider call, ONE repeated call with the new token.
//   - no provider: the 401 of the server reaches the app, no second call.
//   - a provider that throws: the 401 of the server (not the provider's error) reaches the app.
//   - a provider that returns an empty token: the 401 reaches the app, no second call.
//   - a second failure: the error of the repeat reaches the app, no third call, one provider call.
//   - a 401 with another code, a 401 with no code, a 403, a 400 and a 503: the provider is never asked.
//   - three expired calls of one user at once share ONE provider call and each repeats once.
//   - a late 401 (the token was renewed while the call was on its way) reuses the renewed token.
//   - a token the app passes wins over the kept one and is kept for the next call; users do not mix.
//   - a call with no user is never renewed.
//   - a logout clears the tokens; a renewal that ends after it is dropped.
//   - the Keychain copy follows a renewal only for the identified user.
//   - the token is kept in the Keychain with the user, comes back after a relaunch, and a logout,
//     an erase and a reset remove it; it never reaches the offline queue.
//   - the three identity envelopes of the backend and its identify body run through the real transport: only
//     the 401 is renewed, and the repeat is the fixture with the new token.
//
// Every answer of the server comes from the contract fixtures the backend generates from its own code
// (error_*_identity_*, error_403_identity, identify_with_token), read through the real transport, so the status
// and the code are the ones the server sends and no response is written by hand here. Cases with no fixture
// (a 401 of another code, a 401 with no code, a 400 of another code) keep a typed error, not a response body.
//
// feature: identity.token-renewal

import XCTest
@testable import EspressoNotify

final class IdentityTokenTests: XCTestCase {

    // MARK: - fakes

    /// The 401 the backend sends, raised by the real transport from the contract fixture.
    private var expired: EspressoNotifyError!

    override func setUp() async throws {
        try await super.setUp()
        WireStub.reset()
        expired = try await served("error_401_identity_token_expired.json")
    }

    override func tearDown() async throws {
        WireStub.reset()
        try await super.tearDown()
    }

    private static let identifyPath = "/v1/devices/identify"

    private func wireTransport() throws -> EspressoTransport {
        try EspressoTransport(config: EspressoConfig(projectId: "pk_test_token_renewal"),
                              sessionConfiguration: WireStub.sessionConfiguration)
    }

    /// The error the SDK raises for the contract fixture `name`: the fixture is served, the real transport parses it.
    private func served(_ name: String) async throws -> EspressoNotifyError {
        let answer = try ContractFixtures.errorAnswer(name)
        WireStub.script(Self.identifyPath, [.status(answer.status, body: answer.body, headers: answer.headers)])
        do {
            _ = try await wireTransport().send(EspressoRequest(method: "POST", path: Self.identifyPath, body: Data("{}".utf8)),
                                               op: "identify")
        } catch let error as EspressoNotifyError {
            return error
        }
        XCTFail("\(name) must raise")
        throw CancellationError()
    }

    /// The endpoint: answers from a script, in order, and records the token each attempt carried.
    private final class Endpoint: @unchecked Sendable {
        private let lock = NSLock()
        private var script: [Result<String, Error>]
        private var seen: [String?] = []
        init(_ script: [Result<String, Error>]) { self.script = script }
        var tokens: [String?] { lock.withLock { seen } }
        var attempts: Int { lock.withLock { seen.count } }
        func call(_ token: String?) throws -> String {
            let next: Result<String, Error> = lock.withLock {
                seen.append(token)
                return script.isEmpty ? .success("ok") : script.removeFirst()
            }
            return try next.get()
        }
    }

    /// The app's provider: records the external ids it was asked for.
    private final class Provider: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        private let answer: @Sendable (Int) async throws -> String
        init(_ answer: @escaping @Sendable (Int) async throws -> String) { self.answer = answer }
        var calls: [String] { lock.withLock { asked } }
        func call(_ externalId: String) async throws -> String {
            let n = lock.withLock { () -> Int in asked.append(externalId); return asked.count }
            return try await answer(n)
        }
    }

    private actor Gate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            let pending = waiters
            waiters = []
            for waiter in pending { waiter.resume() }
        }
    }

    private final class Renewed: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ user: String, _ token: String) { lock.withLock { items.append("\(user)=\(token)") } }
        var all: [String] { lock.withLock { items } }
    }

    private func renewal(
        _ provider: Provider?,
        stored: @escaping @Sendable (String) async -> String? = { _ in nil },
        renewed: Renewed = Renewed()
    ) -> IdentityTokenRenewal {
        IdentityTokenRenewal(
            provider: provider.map { p in { @Sendable id in try await p.call(id) } },
            stored: stored,
            onRenewed: { renewed.add($0, $1) })
    }

    private static func run(_ renewal: IdentityTokenRenewal, _ endpoint: Endpoint, user: String? = "user-1001",
                     token: String? = "old") async throws -> String {
        try await renewal.run(externalId: user, token: token) { try endpoint.call($0) }
    }

    private func assertHTTP(_ error: Error, _ status: Int, _ code: String?, file: StaticString = #filePath, line: UInt = #line) {
        guard case EspressoNotifyError.http(let s, let c, _, _) = error else {
            return XCTFail("expected an http error, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(s, status, file: file, line: line)
        XCTAssertEqual(c, code, file: file, line: line)
    }

    // MARK: - the renewal

    func testIT1_anExpiredCallAsksTheProviderOnceAndRepeatsOnceWithTheNewToken() async throws {
        let endpoint = Endpoint([.failure(expired), .success("done")])
        let provider = Provider { _ in "fresh" }

        let answer = try await Self.run(renewal(provider), endpoint)

        XCTAssertEqual(answer, "done")
        XCTAssertEqual(provider.calls, ["user-1001"], "the provider is asked once, for the user")
        XCTAssertEqual(endpoint.tokens, ["old", "fresh"], "one call, then one repeat carrying the new token")
    }

    func testIT2_withoutAProviderTheServerAnswerReachesTheAppAndNothingIsRepeated() async throws {
        let endpoint = Endpoint([.failure(expired), .success("done")])
        do {
            _ = try await Self.run(renewal(nil), endpoint)
            XCTFail("must throw")
        } catch { assertHTTP(error, 401, "identity_token_expired") }
        XCTAssertEqual(endpoint.tokens, ["old"])
    }

    func testIT3_aProviderThatThrowsLeavesTheServerAnswerNotItsOwnError() async throws {
        struct AppFailure: Error {}
        let endpoint = Endpoint([.failure(expired), .success("done")])
        let provider = Provider { _ in throw AppFailure() }
        do {
            _ = try await Self.run(renewal(provider), endpoint)
            XCTFail("must throw")
        } catch { assertHTTP(error, 401, "identity_token_expired") }
        XCTAssertEqual(provider.calls.count, 1)
        XCTAssertEqual(endpoint.tokens, ["old"], "no repeat")
    }

    func testIT4_aProviderThatReturnsNothingLeavesTheServerAnswer() async throws {
        let endpoint = Endpoint([.failure(expired), .success("done")])
        let provider = Provider { _ in "" }
        do {
            _ = try await Self.run(renewal(provider), endpoint)
            XCTFail("must throw")
        } catch { assertHTTP(error, 401, "identity_token_expired") }
        XCTAssertEqual(provider.calls.count, 1)
        XCTAssertEqual(endpoint.tokens, ["old"])
    }

    func testIT5_aSecondFailureReachesTheAppWithNoThirdCall() async throws {
        let endpoint = Endpoint([.failure(expired), .failure(expired), .success("done")])
        let provider = Provider { _ in "fresh" }
        do {
            _ = try await Self.run(renewal(provider), endpoint)
            XCTFail("must throw")
        } catch { assertHTTP(error, 401, "identity_token_expired") }
        XCTAssertEqual(provider.calls.count, 1, "one provider call")
        XCTAssertEqual(endpoint.tokens, ["old", "fresh"], "one repeat and no more")
    }

    private func assertNeverRenews(_ failure: EspressoNotifyError, status: Int, code: String?,
                                   file: StaticString = #filePath, line: UInt = #line) async {
        let endpoint = Endpoint([.failure(failure), .success("done")])
        let provider = Provider { _ in "fresh" }
        do {
            _ = try await Self.run(renewal(provider), endpoint)
            XCTFail("must throw", file: file, line: line)
        } catch { assertHTTP(error, status, code, file: file, line: line) }
        XCTAssertEqual(provider.calls.count, 0, "the provider is not asked", file: file, line: line)
        XCTAssertEqual(endpoint.tokens, ["old"], "no repeat", file: file, line: line)
    }

    func testIT6a_aOtherCode401NeverAsksTheProvider() async {
        await assertNeverRenews(.http(status: 401, code: "invalid_project_key", retryAfter: nil, path: "/v1/devices/identify"),
                                status: 401, code: "invalid_project_key")
    }

    func testIT6b_a401WithNoCodeNeverAsksTheProvider() async {
        await assertNeverRenews(.http(status: 401, code: nil, retryAfter: nil, path: "/v1/devices/identify"),
                                status: 401, code: nil)
    }

    func testIT6c_a403NeverAsksTheProvider() async throws {
        await assertNeverRenews(try await served("error_403_identity.json"),
                                status: 403, code: "identity_verification_failed")
    }

    func testIT6d_a400NeverAsksTheProvider() async {
        await assertNeverRenews(.http(status: 400, code: "identity_token_required", retryAfter: nil, path: "/v1/devices/identify"),
                                status: 400, code: "identity_token_required")
    }

    func testIT6e_a503NeverAsksTheProvider() async throws {
        await assertNeverRenews(try await served("error_503_identity_verification_unavailable.json"),
                                status: 503, code: "identity_verification_unavailable")
    }

    func testIT6f_a400IdentityHashUnsupportedNeverAsksTheProvider() async throws {
        await assertNeverRenews(try await served("error_400_identity_hash_unsupported.json"),
                                status: 400, code: "identity_hash_unsupported")
    }

    // MARK: - single flight

    func testIT7_expiredCallsOfOneUserShareOneProviderCall() async throws {
        let gate = Gate()
        let endpoint = Endpoint([])
        let first = Endpoint([.failure(expired)])
        let second = Endpoint([.failure(expired)])
        let third = Endpoint([.failure(expired)])
        let provider = Provider { _ in await gate.wait(); return "fresh" }
        let subject = renewal(provider)

        async let a = Self.run(subject, first)
        async let b = Self.run(subject, second)
        async let c = Self.run(subject, third)

        // Wait until all three met the 401, then let the provider answer.
        for _ in 0..<400 where first.attempts + second.attempts + third.attempts < 3 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(first.attempts + second.attempts + third.attempts, 3)
        await gate.release()
        let answers = try await [a, b, c]

        XCTAssertEqual(answers, ["ok", "ok", "ok"])
        XCTAssertEqual(provider.calls, ["user-1001"], "one provider call for three expired calls")
        XCTAssertEqual(first.tokens, ["old", "fresh"])
        XCTAssertEqual(second.tokens, ["old", "fresh"])
        XCTAssertEqual(third.tokens, ["old", "fresh"])
        XCTAssertEqual(endpoint.attempts, 0)
    }

    func testIT7b_theKeychainCopyIsWrittenOncePerRenewalNotOncePerCaller() async throws {
        let gate = Gate()
        let renewed = Renewed()
        let endpoints = (0..<3).map { _ in Endpoint([.failure(expired)]) }
        let provider = Provider { _ in await gate.wait(); return "fresh" }
        let subject = renewal(provider, renewed: renewed)

        async let a = Self.run(subject, endpoints[0])
        async let b = Self.run(subject, endpoints[1])
        async let c = Self.run(subject, endpoints[2])
        for _ in 0..<400 where endpoints.reduce(0, { $0 + $1.attempts }) < 3 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await gate.release()
        _ = try await [a, b, c]

        XCTAssertEqual(renewed.all, ["user-1001=fresh"])
    }

    func testIT8_aLateExpiredAnswerReusesTheRenewedTokenWithoutAskingTheProviderAgain() async throws {
        let provider = Provider { _ in "fresh" }
        let subject = renewal(provider)
        _ = try await Self.run(subject, Endpoint([]), token: "old")        // "old" is the kept token

        // Call B leaves with "old"; its 401 comes back only after call A renewed the token.
        let started = Gate(), lateGate = Gate()
        let lateSeen = Endpoint([.failure(expired), .success("done")])
        let late = Task {
            try await subject.run(externalId: "user-1001", token: nil) { token -> String in
                if lateSeen.tokens.isEmpty {
                    await started.release()
                    await lateGate.wait()
                }
                return try lateSeen.call(token)
            }
        }
        await started.wait()
        // Call A: expired, renews "old" -> "fresh".
        _ = try await Self.run(subject, Endpoint([.failure(expired)]), token: nil)
        XCTAssertEqual(provider.calls.count, 1)

        await lateGate.release()
        let answer = try await late.value

        XCTAssertEqual(answer, "done")
        XCTAssertEqual(lateSeen.tokens, ["old", "fresh"], "the repeat carries the token call A renewed")
        XCTAssertEqual(provider.calls.count, 1, "the provider is not asked again")
    }

    // MARK: - which token is sent

    func testIT9a_aTokenTheAppPassesIsKeptForTheNextCall() async throws {
        let subject = renewal(nil)
        let first = Endpoint([]), second = Endpoint([])
        _ = try await Self.run(subject, first, token: "from-app")
        _ = try await Self.run(subject, second, token: nil)
        XCTAssertEqual(first.tokens, ["from-app"])
        XCTAssertEqual(second.tokens, ["from-app"], "the kept token is sent when the app passes none")
    }

    func testIT9b_aNewTokenFromTheAppReplacesTheKeptOne() async throws {
        let subject = renewal(nil)
        _ = try await Self.run(subject, Endpoint([]), token: "one")
        let second = Endpoint([]), third = Endpoint([])
        _ = try await Self.run(subject, second, token: "two")
        _ = try await Self.run(subject, third, token: nil)
        XCTAssertEqual(second.tokens, ["two"])
        XCTAssertEqual(third.tokens, ["two"])
    }

    func testIT9c_theTokenOfOneUserIsNeverSentForAnother() async throws {
        let subject = renewal(nil)
        _ = try await Self.run(subject, Endpoint([]), user: "user-1", token: "token-1")
        let other = Endpoint([])
        _ = try await Self.run(subject, other, user: "user-2", token: nil)
        XCTAssertEqual(other.tokens, [nil])
    }

    func testIT9d_theKeychainCopyIsTheLastResort() async throws {
        let subject = renewal(nil, stored: { $0 == "user-1001" ? "from-keychain" : nil })
        let endpoint = Endpoint([])
        _ = try await Self.run(subject, endpoint, token: nil)
        XCTAssertEqual(endpoint.tokens, ["from-keychain"])
    }

    func testIT9e_anEmptyTokenIsNoToken() async throws {
        let endpoint = Endpoint([])
        _ = try await Self.run(renewal(nil), endpoint, token: "")
        XCTAssertEqual(endpoint.tokens, [nil])
    }

    func testIT10_aCallWithNoUserIsNeverRenewed() async throws {
        let provider = Provider { _ in "fresh" }
        let endpoint = Endpoint([.failure(expired), .success("done")])
        do {
            _ = try await Self.run(renewal(provider), endpoint, user: nil, token: "old")
            XCTFail("must throw")
        } catch { assertHTTP(error, 401, "identity_token_expired") }
        XCTAssertEqual(provider.calls.count, 0)
        XCTAssertEqual(endpoint.tokens, ["old"])
    }

    // MARK: - logout

    func testIT11a_aLogoutClearsTheTokens() async throws {
        let subject = renewal(nil)
        _ = try await Self.run(subject, Endpoint([]), token: "from-app")
        await subject.clear()
        let after = Endpoint([])
        _ = try await Self.run(subject, after, token: nil)
        XCTAssertEqual(after.tokens, [nil], "no token survives the logout")
    }

    func testIT11b_aRenewalThatEndsAfterTheLogoutIsDropped() async throws {
        let gate = Gate()
        let renewed = Renewed()
        let provider = Provider { _ in await gate.wait(); return "fresh" }
        let subject = renewal(provider, renewed: renewed)
        let endpoint = Endpoint([.failure(expired), .success("done")])

        // The static name, not `Self`: the dynamic Self of an instance method carries the test case, which is not Sendable,
        // into the task (an error in Swift 6.1, Xcode 16.4).
        let pending = Task { try await IdentityTokenTests.run(subject, endpoint) }
        for _ in 0..<400 where provider.calls.isEmpty {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(provider.calls.count, 1)
        await subject.clear()          // the logout, while the provider is still working
        await gate.release()

        do {
            _ = try await pending.value
            XCTFail("the call must not be repeated with a token minted for a user who logged out")
        } catch { assertHTTP(error, 401, "identity_token_expired") }
        XCTAssertEqual(endpoint.tokens, ["old"], "no repeat")
        XCTAssertEqual(renewed.all, [], "nothing is kept")
        let next = Endpoint([])
        _ = try await Self.run(subject, next, token: nil)
        XCTAssertEqual(next.tokens, [nil], "and nothing comes back")
    }

    // MARK: - the Keychain copy

    private func makeStore() throws -> (store: EspressoStore, keychain: KeychainStore, dir: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_idtoken_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let kc = KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: InMemoryKeychainBackend())
        return (EspressoStore(transport: StubTransport(), container: dir, keychainStore: kc), kc, dir)
    }

    func testIT12a_aRenewedTokenIsKeptInTheKeychainForTheIdentifiedUser() async throws {
        let rig = try makeStore()
        await rig.store.setExternalId("user-1001")
        await rig.store.keepRenewedIdentityToken("fresh", for: "user-1001", keychainStore: rig.keychain)
        let kept = await rig.store.identityToken
        XCTAssertEqual(kept, "fresh")
        XCTAssertEqual(rig.keychain.string(forKey: KeychainStore.Keys.identityToken), "fresh")
    }

    func testIT12b_aRenewalForAnotherUserOrAfterALogoutWritesNothing() async throws {
        let rig = try makeStore()
        await rig.store.setExternalId("user-1001")
        await rig.store.keepRenewedIdentityToken("other", for: "user-2002", keychainStore: rig.keychain)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identityToken))

        await rig.store.setExternalId(nil)   // the logout cleared the user
        await rig.store.keepRenewedIdentityToken("late", for: "user-1001", keychainStore: rig.keychain)
        let kept = await rig.store.identityToken
        XCTAssertNil(kept)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identityToken))
    }

    func testIT12c_theStoreAnswersWithTheTokenOnlyForTheIdentifiedUser() async throws {
        let rig = try makeStore()
        await rig.store.setExternalId("user-1001")
        await rig.store.setIdentityToken("token-1", keychainStore: rig.keychain)
        let mine = await rig.store.identityToken(for: "user-1001")
        let other = await rig.store.identityToken(for: "user-2002")
        XCTAssertEqual(mine, "token-1")
        XCTAssertNil(other)
    }

    func testIT13a_theTokenComesBackAfterARelaunchWithTheUser() async throws {
        let rig = try makeStore()
        rig.keychain.set("user-1001", forKey: KeychainStore.Keys.identity)
        await rig.store.setExternalId("user-1001")
        await rig.store.setIdentityToken("token-1", keychainStore: rig.keychain)

        let relaunched = EspressoStore(transport: StubTransport(), container: try makeStore().dir, keychainStore: rig.keychain)
        let restored = await relaunched.identityToken
        XCTAssertEqual(restored, "token-1")
    }

    func testIT13b_aTokenWithoutAUserIsNotRestored() async throws {
        let rig = try makeStore()
        rig.keychain.set("orphan", forKey: KeychainStore.Keys.identityToken)
        let relaunched = EspressoStore(transport: StubTransport(), container: try makeStore().dir, keychainStore: rig.keychain)
        let restored = await relaunched.identityToken
        XCTAssertNil(restored)
    }

    func testIT13c_aLogoutRemovesTheTokenFromMemoryAndTheKeychain() async throws {
        let rig = try makeStore()
        await rig.store.setExternalId("user-1001")
        await rig.store.setIdentityToken("token-1", keychainStore: rig.keychain)
        await rig.store.setIdentityToken(nil, keychainStore: rig.keychain)
        let kept = await rig.store.identityToken
        XCTAssertNil(kept)
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identityToken))
    }

    func testIT13d_anEraseClearsTheTokenInMemory() async throws {
        let rig = try makeStore()
        await rig.store.setExternalId("user-1001")
        await rig.store.setIdentityToken("token-1", keychainStore: rig.keychain)
        await rig.store.eraseAll()
        let kept = await rig.store.identityToken
        XCTAssertNil(kept)
    }

    func testIT13e_aResetWipesTheNewKeyAndTheOldOne() throws {
        let rig = try makeStore()
        rig.keychain.set("token-1", forKey: KeychainStore.Keys.identityToken)
        rig.keychain.set("hash-from-an-older-version", forKey: KeychainStore.Keys.legacyIdentityProof)
        rig.keychain.deleteAll()
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.identityToken))
        XCTAssertNil(rig.keychain.string(forKey: KeychainStore.Keys.legacyIdentityProof))
    }

    func testIT13f_theTokenNeverReachesTheOfflineQueue() async throws {
        let rig = try makeStore()
        let failing = StubTransport(); failing.setResponses([.failure(URLError(.notConnectedToInternet))])
        let store = EspressoStore(transport: failing, container: rig.dir, keychainStore: rig.keychain)
        await store.setExternalId("user-1001")
        await store.setIdentityToken("secret-token-value", keychainStore: rig.keychain)
        await store.enqueue(endpoint: "/v1/notifications/track", body: Data("{\"event\":\"x\"}".utf8), triggerFlush: false)

        let secret = Data("secret-token-value".utf8)
        for name in try FileManager.default.contentsOfDirectory(atPath: rig.dir.path) {
            let data = try Data(contentsOf: rig.dir.appendingPathComponent(name))
            XCTAssertNil(data.range(of: secret), "\(name) must not hold the token")
        }
    }

    // MARK: - the backend envelopes and bodies through the real transport

    func testIT14a_theExpiredEnvelopeIsRenewedOnceAndTheRepeatIsTheIdentifyBodyOfTheFixture() async throws {
        let fixture = try ContractFixtures.object("identify_with_token.json")
        let fresh = try XCTUnwrap(fixture["identity_token"] as? String)
        let answer = try ContractFixtures.errorAnswer("error_401_identity_token_expired.json")
        WireStub.reset()
        WireStub.script(Self.identifyPath, [
            .status(answer.status, body: answer.body, headers: answer.headers),
            .status(200, body: try ContractFixtures.body("register_response.json"))])
        let transport = try wireTransport()
        let provider = Provider { _ in fresh }
        let fixtureBytes = try ContractFixtures.data("identify_with_token.json")

        _ = try await renewal(provider).run(externalId: "user-1001", token: "old-token") { sent in
            var body = try XCTUnwrap(JSONSerialization.jsonObject(with: fixtureBytes) as? [String: Any])
            body["identity_token"] = sent
            let data = try JSONSerialization.data(withJSONObject: body)
            return try await transport.send(EspressoRequest(method: "POST", path: Self.identifyPath, body: data), op: "identify")
        }

        let hits = WireStub.hits(to: Self.identifyPath)
        XCTAssertEqual(provider.calls, ["user-1001"], "the provider is asked once, for the user")
        XCTAssertEqual(hits.count, 2, "one request and one repeat")
        XCTAssertEqual(hits.first?.json?["identity_token"] as? String, "old-token")
        let repeated = try XCTUnwrap(hits.last?.json)
        XCTAssertEqual(NSDictionary(dictionary: repeated), NSDictionary(dictionary: fixture),
                       "the repeated identify body equals the generated fixture")
    }

    func testIT14b_theOtherTwoIdentityEnvelopesReachTheAppWithOneRequestAndNoProviderCall() async throws {
        for (name, status, code) in [("error_400_identity_hash_unsupported.json", 400, "identity_hash_unsupported"),
                                     ("error_503_identity_verification_unavailable.json", 503, "identity_verification_unavailable")] {
            let answer = try ContractFixtures.errorAnswer(name)
            WireStub.reset()
            WireStub.script(Self.identifyPath, [.status(answer.status, body: answer.body, headers: answer.headers)])
            let transport = try wireTransport()
            let provider = Provider { _ in "fresh" }

            do {
                _ = try await renewal(provider).run(externalId: "user-1001", token: "old") { _ in
                    try await transport.send(EspressoRequest(method: "POST", path: Self.identifyPath, body: Data("{}".utf8)), op: "identify")
                }
                XCTFail("\(name) must throw")
            } catch { assertHTTP(error, status, code) }

            XCTAssertEqual(WireStub.hits(to: Self.identifyPath).count, 1, "\(name): one request")
            XCTAssertEqual(provider.calls.count, 0, "\(name): provider not asked")
        }
    }
}
