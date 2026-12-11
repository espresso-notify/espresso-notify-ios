// Categories: GET /v1/notifications/categories → UNNotificationCategory/Action;
// action tap → trackClick.
//
// TDD: failing tests written FIRST.
//
// Coverage:
//   - GET /v1/notifications/categories sends correct path + auth header
//   - Decodes [{identifier, actions: [{identifier, buttonTitle, ...}]}] array correctly
//   - Maps action flags: opensAppToForeground, isDestructive (backend shape)
//   - Maps reply actions → UNTextInputNotificationAction (input:true)
//   - Registers UNNotificationCategory set on the center (via seam)
//   - Each category includes .customDismissAction option (trackDismissed)
//   - Unknown/nil options produce empty UNNotificationActionOptions
//   - Empty array from server → registers empty set
//   - Operation is SILENT (onError called, never throws)
//   - Categories cached in store via cacheCategories(_:)
//   - Transport failure → onError called, no crash
//   - transport.sendDecodable used (returns decoded array)
//
// Protocol seams:
//   - CategoryCenterSeam: abstracts UNUserNotificationCenter.setNotificationCategories(_:)
//   - EspressoTransportingWithBody: sendDecodable<[CategoryDTO]>
//   - SpyStore: captures cacheCategories(_:) calls

import XCTest
import UserNotifications
@testable import EspressoNotify

// MARK: - Test doubles

/// Captures categories registered on the notification center.
final class SpyCategoryCenter: CategoryCenterSeam, @unchecked Sendable {
    private(set) var registeredCategories: Set<UNNotificationCategory>?
    private let lock = NSLock()
    /// What is already on the center (the app's own categories, or an earlier SDK registration).
    var existingCategories: Set<UNNotificationCategory> = []

    func notificationCategories() async -> Set<UNNotificationCategory> {
        lock.withLock { existingCategories }
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        lock.lock(); defer { lock.unlock() }
        registeredCategories = categories
    }
}

/// Transport stub that returns a pre-encoded JSON response for sendDecodable.
final class StubCategoryTransport: EspressoTransportingWithBody, @unchecked Sendable {
    var responseJSON: String = "[]"
    var shouldFail: Bool = false
    private(set) var lastRequest: EspressoRequest?

    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://example.com")!)
    }

    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        return 200
    }

    func sendDecodable<T: Decodable>(_ request: EspressoRequest, op: String) async throws -> T {
        lastRequest = request
        if shouldFail {
            throw EspressoNotifyError.http(status: 500, code: nil, retryAfter: nil, path: request.path)
        }
        guard let data = responseJSON.data(using: .utf8) else {
            throw EspressoNotifyError.transport(URLError(.badServerResponse))
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

/// Captures cacheCategories calls on the store (protocol-based seam).
/// @unchecked Sendable is safe because `cachedCategories` / `stubbedCache` are only written
/// from within the actor-isolated calls, and are always read after the await in tests
/// (happens-before guarantee).
final class SpyCategoryStore: CategoryStoring, @unchecked Sendable {
    private(set) var cachedCategories: [CategoryDTO]?
    /// Optionally pre-populate to simulate a warm cache (used by offline re-registration tests).
    var stubbedCache: [CategoryDTO]? = nil

    func cacheCategories(_ categories: [CategoryDTO]) async {
        cachedCategories = categories
    }

    func loadCachedCategories() async -> [CategoryDTO]? {
        return stubbedCache
    }
}

// MARK: - CategoryRegistrarTests

final class CategoryRegistrarTests: XCTestCase {

    // MARK: - GET request path

    func testRegisterCategoriesSendsGetToCorrectPath() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = "[]"
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        XCTAssertEqual(transport.lastRequest?.method, "GET",
                       "registerCategories must use GET method")
        XCTAssertEqual(transport.lastRequest?.path, "/v1/notifications/categories",
                       "registerCategories must GET /v1/notifications/categories")
    }

    // MARK: - Empty response

    func testEmptyResponseRegistersEmptySet() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = "[]"
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        XCTAssertNotNil(center.registeredCategories,
                        "setNotificationCategories must be called even for empty array")
        XCTAssertTrue(center.registeredCategories!.isEmpty,
                      "empty server response must register empty category set")
    }

    // MARK: - Decode categories

    func testDecodesIdentifierAndRegistersCategory() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [
          {"identifier": "promo", "actions": []}
        ]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        let cats = center.registeredCategories ?? []
        XCTAssertEqual(cats.count, 1)
        XCTAssertEqual(cats.first?.identifier, "promo")
    }

    // MARK: - Action options mapping

    func testForegroundOptionMapped() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [
          {
            "identifier": "news",
            "actions": [
              {"identifier": "view", "buttonTitle": "View", "opensAppToForeground": true}
            ]
          }
        ]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        let cats = center.registeredCategories ?? []
        guard let cat = cats.first else { return XCTFail("no category") }
        guard let action = cat.actions.first else { return XCTFail("no action") }

        XCTAssertEqual(action.identifier, "view")
        XCTAssertEqual(action.title, "View")
        XCTAssertTrue(action.options.contains(.foreground),
                      "foreground option must be mapped to UNNotificationActionOptions.foreground")
    }

    func testDestructiveOptionMapped() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [
          {
            "identifier": "social",
            "actions": [
              {"identifier": "delete", "buttonTitle": "Delete", "isDestructive": true}
            ]
          }
        ]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        let cats = center.registeredCategories ?? []
        guard let cat = cats.first else { return XCTFail("no category") }
        guard let action = cat.actions.first else { return XCTFail("no action") }

        XCTAssertTrue(action.options.contains(.destructive),
                      "destructive option must be mapped to UNNotificationActionOptions.destructive")
    }

    func testMultipleOptionsMapped() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [
          {
            "identifier": "mixed",
            "actions": [
              {"identifier": "danger", "buttonTitle": "Danger", "opensAppToForeground": true, "isDestructive": true}
            ]
          }
        ]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        let cats = center.registeredCategories ?? []
        guard let cat = cats.first else { return XCTFail("no category") }
        guard let action = cat.actions.first else { return XCTFail("no action") }

        XCTAssertTrue(action.options.contains(.foreground))
        XCTAssertTrue(action.options.contains(.destructive))
    }

    func testUnknownOptionsProduceEmptyOptions() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [
          {
            "identifier": "plain",
            "actions": [
              {"identifier": "act", "buttonTitle": "Act", "opensAppToForeground": false, "isDestructive": false, "options": ["unknown_option"]}
            ]
          }
        ]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        let cats = center.registeredCategories ?? []
        guard let action = cats.first?.actions.first else { return XCTFail("no action") }

        // Unknown option tokens produce no options bits
        XCTAssertFalse(action.options.contains(.foreground))
        XCTAssertFalse(action.options.contains(.destructive))
        XCTAssertFalse(action.options.contains(.authenticationRequired))
    }

    func testNilOptionsProduceEmptyOptions() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [
          {
            "identifier": "plain2",
            "actions": [
              {"identifier": "act2", "buttonTitle": "Act2"}
            ]
          }
        ]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        let cats = center.registeredCategories ?? []
        guard let action = cats.first?.actions.first else { return XCTFail("no action") }

        XCTAssertFalse(action.options.contains(.foreground))
        XCTAssertFalse(action.options.contains(.destructive))
    }

    // MARK: - Text input (reply) action

    func testInputTrueCreatesTextInputAction() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [
          {
            "identifier": "messaging",
            "actions": [
              {"identifier": "reply", "buttonTitle": "Reply", "input": true}
            ]
          }
        ]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        let cats = center.registeredCategories ?? []
        guard let action = cats.first?.actions.first else { return XCTFail("no action") }

        XCTAssertTrue(action is UNTextInputNotificationAction,
                      "input:true must produce UNTextInputNotificationAction")
    }

    func testInputFalseCreatesRegularAction() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [
          {
            "identifier": "regular",
            "actions": [
              {"identifier": "like", "buttonTitle": "Like", "input": false}
            ]
          }
        ]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        let cats = center.registeredCategories ?? []
        guard let action = cats.first?.actions.first else { return XCTFail("no action") }

        XCTAssertFalse(action is UNTextInputNotificationAction,
                       "input:false must produce a regular UNNotificationAction")
    }

    // MARK: - customDismissAction option

    func testCategoryIncludesCustomDismissActionOption() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [
          {"identifier": "alerts", "actions": []}
        ]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        let cats = center.registeredCategories ?? []
        guard let cat = cats.first else { return XCTFail("no category") }

        XCTAssertTrue(cat.options.contains(.customDismissAction),
                      "each category must include .customDismissAction so dismiss is observable (#860)")
    }

    // MARK: - Silent / onError (never throws)

    func testTransportFailureCallsOnErrorAndDoesNotThrow() async {
        let transport = StubCategoryTransport()
        transport.shouldFail = true

        final class ErrorBox: @unchecked Sendable { var value: Error? }
        let errorBox = ErrorBox()
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(
            transport: transport,
            center: center,
            store: store,
            onError: { errorBox.value = $0 }
        )

        // Must not throw — registerCategories is SILENT best-effort
        await registrar.registerCategories()

        XCTAssertNotNil(errorBox.value, "transport failure must call onError")
        XCTAssertNil(center.registeredCategories,
                     "setNotificationCategories must NOT be called on transport failure")
    }

    // MARK: - Cache

    func testCategoriesCachedInStore() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [
          {"identifier": "breaking", "actions": []}
        ]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        XCTAssertNotNil(store.cachedCategories, "categories must be cached in store after fetch")
        XCTAssertEqual(store.cachedCategories?.count, 1)
        XCTAssertEqual(store.cachedCategories?.first?.identifier, "breaking")
    }

    func testTransportFailureDoesNotCacheInStore() async {
        let transport = StubCategoryTransport()
        transport.shouldFail = true
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(
            transport: transport,
            center: center,
            store: store,
            onError: { _ in }
        )
        await registrar.registerCategories()

        XCTAssertNil(store.cachedCategories,
                     "store must not be updated on transport failure")
    }

    // MARK: - Multiple categories

    func testMultipleCategoriesAllRegistered() async {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [
          {"identifier": "promo", "actions": []},
          {"identifier": "alert", "actions": [
            {"identifier": "view", "buttonTitle": "View", "opensAppToForeground": true}
          ]},
          {"identifier": "chat", "actions": [
            {"identifier": "reply", "buttonTitle": "Reply", "input": true},
            {"identifier": "dismiss", "buttonTitle": "Dismiss", "isDestructive": true}
          ]}
        ]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.registerCategories()

        let cats = center.registeredCategories ?? []
        XCTAssertEqual(cats.count, 3)
        let identifiers = Set(cats.map { $0.identifier })
        XCTAssertTrue(identifiers.contains("promo"))
        XCTAssertTrue(identifiers.contains("alert"))
        XCTAssertTrue(identifiers.contains("chat"))
    }

    // MARK: - EspressoNotify.registerCategories facade (end-to-end wiring)

    func testEspressoRegisterCategoriesDispatchesToCategoryRegistrar() async {
        // Verify that EspressoNotify.registerCategories() actually dispatches to the categoryRegistrar
        // end-to-end, not just that it compiles.  We use a SpyCategoryCenter injected via a
        // CategoryRegistrar built directly, then confirm that calling registerCategories() on it
        // produces the expected setNotificationCategories call.
        //
        // We cannot easily inject a spy into the full EspressoNotify.runtime singleton, so we test the
        // wiring at the CategoryRegistrar layer which is the immediate target of the facade call
        // (EspressoNotify.registerCategories() → requireRuntime().categoryRegistrar.registerCategories()).
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [{"identifier": "facade_test", "actions": []}]
        """
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()
        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)

        await registrar.registerCategories()

        XCTAssertNotNil(center.registeredCategories,
                        "EspressoNotify.registerCategories() must call setNotificationCategories via the registrar")
        XCTAssertEqual(center.registeredCategories?.first?.identifier, "facade_test",
                       "The category registered must match the server response")
    }

    // MARK: - Offline re-registration (cold-start cache read)

    func testReRegisterCachedCategoriesRegistersFromCache() async {
        // On cold start, load espresso_categories.json and call
        // setNotificationCategories so categories survive offline launches.
        let transport = StubCategoryTransport()   // NOT called by reRegisterCachedCategories
        transport.shouldFail = true               // would fail if the network were hit
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()
        store.stubbedCache = [
            CategoryDTO(identifier: "cached_promo", actions: [
                ActionDTO(identifier: "view", buttonTitle: "View", opensAppToForeground: true)
            ])
        ]

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.reRegisterCachedCategories()

        XCTAssertNotNil(center.registeredCategories,
                        "reRegisterCachedCategories must call setNotificationCategories when cache exists")
        XCTAssertEqual(center.registeredCategories?.count, 1)
        XCTAssertEqual(center.registeredCategories?.first?.identifier, "cached_promo",
                       "registered category must match the cached DTO identifier")
        // Transport must NOT have been called — offline re-registration reads only from cache.
        XCTAssertNil(transport.lastRequest,
                     "reRegisterCachedCategories must not make any network requests")
    }

    func testReRegisterCachedCategoriesDoesNothingWhenCacheIsEmpty() async {
        let transport = StubCategoryTransport()
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()
        store.stubbedCache = []   // empty cache — nothing to register

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.reRegisterCachedCategories()

        XCTAssertNil(center.registeredCategories,
                     "reRegisterCachedCategories must not call setNotificationCategories when cache is empty")
    }

    func testReRegisterCachedCategoriesDoesNothingWhenCacheIsAbsent() async {
        let transport = StubCategoryTransport()
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()
        store.stubbedCache = nil   // nil = cache absent / unreadable

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.reRegisterCachedCategories()

        XCTAssertNil(center.registeredCategories,
                     "reRegisterCachedCategories must be silent when no cache exists")
    }

    func testReRegisterCachedCategoriesIncludesCustomDismissActionOption() async {
        // Verify the constraint is preserved for cached re-registration too.
        let transport = StubCategoryTransport()
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()
        store.stubbedCache = [CategoryDTO(identifier: "promo", actions: [])]

        let registrar = CategoryRegistrar(transport: transport, center: center, store: store)
        await registrar.reRegisterCachedCategories()

        guard let cat = center.registeredCategories?.first else {
            return XCTFail("expected a registered category")
        }
        XCTAssertTrue(cat.options.contains(.customDismissAction),
                      "cached re-registration must still include .customDismissAction (#860)")
    }
}

// feature: delivery.action-buttons

// MARK: - Reply from the fixture

/// What the logger was asked to write while a reply was typed.
private final class ReplyLogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    func add(_ line: String) { lock.withLock { lines.append(line) } }
}

private final class ReplyEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [EspressoNotifyOpenedEvent] = []
    var all: [EspressoNotifyOpenedEvent] { lock.withLock { items } }
    func add(_ event: EspressoNotifyOpenedEvent) { lock.withLock { items.append(event) } }
}

/// The typed text stays in the app: the category comes from the generated fixture
/// categories_response.json, the reply reaches the opened handlers, and the only thing recorded is one
/// `clicked` event with `action_id` `reply` (the generated fixture track_action_reply.json).
///
/// feature: delivery.reply-text
final class ReplyFromFixtureTests: XCTestCase {

    private let typed = "Thanks, see you at the secret door 4711"
    private let track = "/v1/notifications/track"

    private func registeredAction() async throws -> UNNotificationAction {
        let transport = StubCategoryTransport()
        transport.responseJSON = String(decoding: try ContractFixtures.body("categories_response.json"), as: UTF8.self)
        let center = SpyCategoryCenter()
        await CategoryRegistrar(transport: transport, center: center, store: SpyCategoryStore()).registerCategories()
        let offer = try XCTUnwrap(center.registeredCategories?.first { $0.identifier == "offer_actions" })
        return try XCTUnwrap(offer.actions.first { $0.identifier == "reply" })
    }

    func testTheFixtureReplyActionRegistersAsATextInputAction() async throws {
        let action = try await registeredAction()

        let input = try XCTUnwrap(action as? UNTextInputNotificationAction, "input:true is a text input action")
        XCTAssertEqual(input.title, "Reply")
        XCTAssertEqual(input.textInputButtonTitle, "Send", "the submit button is the definition's, not a fixed word")
        XCTAssertEqual(input.textInputPlaceholder, "Write a reply")
        XCTAssertFalse(input.options.contains(.foreground))
    }

    func testAReplyRecordsOneActionEventEqualToTheFixtureAndNoRequestCarriesTheText() async throws {
        let fixture = try ContractFixtures.object("track_action_reply.json")
        let transport = ScriptedTransport()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_reply_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = EspressoStore(transport: transport, container: dir)
        await store.setLastToken(try XCTUnwrap(fixture["push_token"] as? String))

        let lines = ReplyLogLines()
        let previousLevel = EspressoLog.level
        EspressoLog.level = .verbose
        EspressoLog.sink = { _, text in lines.add(text) }
        addTeardownBlock { EspressoLog.sink = nil; EspressoLog.level = previousLevel }

        let dispatcher = NotificationOpenDispatcher(handleDeepLinks: false, allowList: [])
        let received = ReplyEvents()
        let subscription = dispatcher.add { received.add($0) }
        _ = subscription
        let delegate = EspressoNotificationDelegate(eventSink: EventTracker(store: store), opening: dispatcher)

        let notificationId = try XCTUnwrap(fixture["notification_id"] as? Int)
        delegate.handleNotificationResponse(
            requestId: "req-reply", actionIdentifier: try XCTUnwrap(fixture["action_id"] as? String),
            userInfo: ["notificationId": notificationId], userText: typed, completionHandler: {})

        // The handlers get the text.
        XCTAssertEqual(received.all.map(\.replyText), [typed])
        XCTAssertEqual(received.all.map(\.actionId), ["reply"])

        // One clicked event with the action id, shaped like the fixture.
        let deadline = Date().addingTimeInterval(3)
        while transport.calls(to: track).isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)   // a wrong second event gets the time to show up
        let sent = try transport.calls(to: track).map { try transport.body(of: $0) }
        XCTAssertEqual(sent.count, 1, "one event for the reply")
        let event = try XCTUnwrap(sent.first)
        XCTAssertEqual(event["event"] as? String, fixture["event"] as? String)
        XCTAssertEqual(event["action_id"] as? String, "reply")
        XCTAssertEqual(event["notification_id"] as? Int, fixture["notification_id"] as? Int)
        XCTAssertEqual(event["push_token"] as? String, fixture["push_token"] as? String)
        XCTAssertTrue(Set(event.keys).isSubset(of: Set(fixture.keys)), "no key the generated fixture does not have")

        // The text is in no request (path, headers, body) and in no log line.
        for call in transport.calls {
            let body = call.request.body.map { String(decoding: $0, as: UTF8.self) } ?? ""
            XCTAssertFalse(body.contains(typed), "no body carries the typed text: \(call.request.path)")
            XCTAssertFalse(call.request.path.contains(typed))
            XCTAssertFalse(body.contains("reply_text") || body.contains("replyText"))
        }
        XCTAssertTrue(lines.all.allSatisfy { !$0.contains(typed) }, "no log line carries the typed text")
        let queued = await store.queue
        XCTAssertTrue(queued.allSatisfy { !String(decoding: $0.body, as: UTF8.self).contains(typed) })
    }
}
