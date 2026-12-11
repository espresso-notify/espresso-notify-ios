// getPreferences() and setPreferences() over
// POST /v1/preferences/query and POST /v1/preferences, with the limits of the React Native SDK.
//
//   - getPreferences: the body of the fixture, the answer of the fixture
//   - setPreferences: the body of the fixture, the answer of the fixture
//   - the user comes from the argument, else from the identified user; no user or token is an error
//   - the limits: 1 to 50 preferences, an identifier of 1 to 64 bytes that is not blank
//   - every failure throws: typed HTTP error, consent, disabled, not initialized
//
// Bodies and answers are the generated fixtures preferences_query_request/response and
// preferences_set_request/response; the running SDK is started against `WireStub`.

import XCTest
@testable import EspressoNotify

final class PreferencesTests: XCTestCase {

    private let query = "/v1/preferences/query"
    private let set = "/v1/preferences"

    private var fixtureToken = ""
    private var fixtureUser = ""

    override func setUpWithError() throws {
        try super.setUpWithError()
        WireStub.reset()
        EspressoNotify.runtime = nil
        let request = try ContractFixtures.object("preferences_query_request.json")
        fixtureToken = request["push_token"] as! String
        fixtureUser = request["external_id"] as! String
    }

    override func tearDown() {
        EspressoNotify.runtime = nil
        WireStub.reset()
        super.tearDown()
    }

    private func start(requireConsent: Bool = false, identified: Bool = true, withToken: Bool = true) async throws {
        try EspressoNotify.initialize(
            EspressoConfig(projectId: "pk_test_abc123", requireConsent: requireConsent),
            keychainBackend: InMemoryKeychainBackend(), sessionConfiguration: WireStub.sessionConfiguration)
        let store = EspressoNotify.runtime!.store
        if withToken { await store.setLastToken(fixtureToken) }
        if identified { await store.setExternalId(fixtureUser) }
    }

    private func answer(_ fixture: String) throws -> WireStub.Reply {
        .status(200, body: try ContractFixtures.body(fixture))
    }


    func testPR1_getPreferencesSendsTheFixtureBodyAndReadsTheFixtureAnswer() async throws {
        try await start()
        WireStub.script(query, [try answer("preferences_query_response.json")])

        let preferences = try await EspressoNotify.getPreferences()

        XCTAssertEqual(preferences, [EspressoNotify.Preference(categoryIdentifier: "offer_actions", optedOut: true)])
        let hit = try XCTUnwrap(WireStub.hits(to: query).first)
        XCTAssertEqual(hit.method, "POST")
        let sent = try XCTUnwrap(hit.json)
        let want = try ContractFixtures.object("preferences_query_request.json")
        XCTAssertEqual(Set(sent.keys), Set(want.keys))
        XCTAssertEqual(sent["external_id"] as? String, want["external_id"] as? String)
        XCTAssertEqual(sent["push_token"] as? String, want["push_token"] as? String)
        XCTAssertEqual(hit.headers["Authorization"], "Bearer pk_test_abc123")
    }

    func testPR1b_anEmptyAnswerIsAnEmptyList() async throws {
        try await start()
        WireStub.script(query, [.status(200, body: Data("[]".utf8))])
        let preferences = try await EspressoNotify.getPreferences()
        XCTAssertEqual(preferences, [])
    }


    func testPR2_setPreferencesSendsTheFixtureBodyAndReturnsTheUpdatedCount() async throws {
        try await start()
        WireStub.script(set, [try answer("preferences_set_response.json")])
        let want = try ContractFixtures.object("preferences_set_request.json")
        let item = try XCTUnwrap((want["preferences"] as? [[String: Any]])?.first)

        let updated = try await EspressoNotify.setPreferences([
            EspressoNotify.Preference(categoryIdentifier: item["category_identifier"] as! String, optedOut: item["opted_out"] as! Bool),
        ])

        XCTAssertEqual(updated, 1)
        let sent = try XCTUnwrap(WireStub.hits(to: set).first?.json)
        XCTAssertEqual(Set(sent.keys), Set(want.keys))
        XCTAssertEqual(sent["external_id"] as? String, want["external_id"] as? String)
        XCTAssertEqual(sent["push_token"] as? String, want["push_token"] as? String)
        let sentItems = try XCTUnwrap(sent["preferences"] as? [[String: Any]])
        XCTAssertEqual(sentItems.count, 1)
        XCTAssertEqual(sentItems[0]["category_identifier"] as? String, item["category_identifier"] as? String)
        XCTAssertEqual(sentItems[0]["opted_out"] as? Bool, item["opted_out"] as? Bool)
        XCTAssertEqual(Set(sentItems[0].keys), Set(item.keys))
    }


    func testPR3_anExplicitUserWinsOverTheIdentifiedOne() async throws {
        try await start()
        WireStub.script(query, [.status(200, body: Data("[]".utf8))])
        _ = try await EspressoNotify.getPreferences(externalId: "someone-else")
        XCTAssertEqual(WireStub.hits(to: query).first?.json?["external_id"] as? String, "someone-else")
    }

    func testPR3b_withoutAUserOrATokenItThrowsBeforeTheCall() async throws {
        try await start(identified: false)
        await assertInvalid { _ = try await EspressoNotify.getPreferences() }
        await assertInvalid { _ = try await EspressoNotify.setPreferences([.init(categoryIdentifier: "a", optedOut: true)]) }
        XCTAssertEqual(WireStub.allHits.count, 0)

        EspressoNotify.runtime = nil
        try await start(withToken: false)
        await assertInvalid { _ = try await EspressoNotify.getPreferences() }
        XCTAssertEqual(WireStub.allHits.count, 0)
    }

    private func assertInvalid(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await body(); XCTFail("must throw", file: file, line: line) }
        catch EspressoNotifyError.invalidArgument { /* expected */ }
        catch { XCTFail("wrong error: \(error)", file: file, line: line) }
    }


    func testPR4_theLimitsAreCheckedBeforeAnyCall() async throws {
        try await start()
        let ok = EspressoNotify.Preference(categoryIdentifier: "promotions", optedOut: true)
        await assertInvalid { _ = try await EspressoNotify.setPreferences([]) }
        await assertInvalid { _ = try await EspressoNotify.setPreferences(Array(repeating: ok, count: 51)) }
        for bad in ["", " ", "\n\t", String(repeating: "a", count: 65), String(repeating: "é", count: 33)] {
            await assertInvalid { _ = try await EspressoNotify.setPreferences([.init(categoryIdentifier: bad, optedOut: false)]) }
        }
        XCTAssertEqual(WireStub.allHits.count, 0, "nothing was sent")
    }

    func testPR4b_theEdgesOfTheLimitsAreAccepted() async throws {
        try await start()
        WireStub.script(set, [.status(200, body: Data(#"{"updated":50}"#.utf8)), .status(200, body: Data(#"{"updated":1}"#.utf8)),
                              .status(200, body: Data(#"{"updated":1}"#.utf8))])
        let many = (0..<50).map { EspressoNotify.Preference(categoryIdentifier: "c\($0)", optedOut: $0 % 2 == 0) }
        let updated = try await EspressoNotify.setPreferences(many)
        XCTAssertEqual(updated, 50)
        let sentCount = (WireStub.hits(to: set).first?.json?["preferences"] as? [Any])?.count
        XCTAssertEqual(sentCount, 50)

        _ = try await EspressoNotify.setPreferences([.init(categoryIdentifier: String(repeating: "a", count: 64), optedOut: true)])
        _ = try await EspressoNotify.setPreferences([.init(categoryIdentifier: String(repeating: "é", count: 32), optedOut: true)])   // 64 bytes
        XCTAssertEqual(WireStub.hits(to: set).count, 3)
    }

    func testPR4c_theCountComesFromTheListWhenTheAnswerHasNone() async throws {
        try await start()
        WireStub.script(set, [.status(200, body: Data("{}".utf8))])
        let updated = try await EspressoNotify.setPreferences([.init(categoryIdentifier: "a", optedOut: true),
                                                               .init(categoryIdentifier: "b", optedOut: false)])
        XCTAssertEqual(updated, 2)
    }


    func testPR5_aFailedCallThrowsTheTypedError() async throws {
        try await start()
        let refusal = try ContractFixtures.errorAnswer("error_403_identity.json")
        WireStub.script(query, [.status(refusal.status, body: refusal.body)])
        do {
            _ = try await EspressoNotify.getPreferences()
            XCTFail("must throw")
        } catch EspressoNotifyError.http(let status, let code, _, let path) {
            XCTAssertEqual(status, 403)
            XCTAssertEqual(code, "identity_verification_failed")
            XCTAssertEqual(path, query)
        }

        WireStub.script(set, [.status(429, body: Data(#"{"code":"rate_limited"}"#.utf8), headers: ["Retry-After": "30"])])
        do {
            _ = try await EspressoNotify.setPreferences([.init(categoryIdentifier: "a", optedOut: true)])
            XCTFail("must throw")
        } catch EspressoNotifyError.http(let status, _, let retryAfter, _) {
            XCTAssertEqual(status, 429)
            XCTAssertEqual(retryAfter, 30)
        }

        WireStub.script(query, [.offline])
        do {
            _ = try await EspressoNotify.getPreferences()
            XCTFail("must throw")
        } catch EspressoNotifyError.transport { /* expected */ }
    }

    func testPR5b_withoutConsentNothingIsSent() async throws {
        try await start(requireConsent: true)
        do { _ = try await EspressoNotify.getPreferences(); XCTFail("must throw") } catch EspressoNotifyError.consentRequired {}
        do { _ = try await EspressoNotify.setPreferences([.init(categoryIdentifier: "a", optedOut: true)]); XCTFail("must throw") }
        catch EspressoNotifyError.consentRequired {}
        XCTAssertEqual(WireStub.allHits.count, 0)
    }

    func testPR5c_aDisabledSdkThrowsAndNamesTheWayBack() async throws {
        try await start()
        await EspressoNotify.disableSDK()
        do { _ = try await EspressoNotify.getPreferences(); XCTFail("must throw") }
        catch let error as EspressoNotifyError {
            guard case .sdkDisabled = error else { return XCTFail("\(error)") }
            XCTAssertTrue(error.errorDescription?.contains("EspressoNotify.enableSDK()") == true)
        }
        XCTAssertEqual(WireStub.allHits.count, 0)

        await EspressoNotify.enableSDK()
        WireStub.script(query, [.status(200, body: Data("[]".utf8))])
        _ = try await EspressoNotify.getPreferences()
        XCTAssertEqual(WireStub.hits(to: query).count, 1)
    }

    func testPR5d_beforeInitializeItThrowsNotInitialized() async {
        do { _ = try await EspressoNotify.getPreferences(); XCTFail("must throw") } catch EspressoNotifyError.notInitialized {}
        catch { XCTFail("\(error)") }
        do { _ = try await EspressoNotify.setPreferences([.init(categoryIdentifier: "a", optedOut: true)]); XCTFail("must throw") }
        catch EspressoNotifyError.notInitialized {} catch { XCTFail("\(error)") }
    }
}

// feature: metadata.preferences
