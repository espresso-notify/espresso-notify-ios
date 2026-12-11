// The categories the backend sends register, next to
// the app's own, and the text-input button takes its title from the definition.
//
// The wire body is the contract fixture categories_response.json, generated from the backend
// controller (`identifier`, `actions[].identifier/buttonTitle/opensAppToForeground/isDestructive`).
// The old tests fed `{id, title, options}`, a shape the backend never sent.

import XCTest
import UserNotifications
@testable import EspressoNotify

final class CategoryMergeTests: XCTestCase {

    private func fixtureTransport() throws -> StubCategoryTransport {
        let transport = StubCategoryTransport()
        transport.responseJSON = String(decoding: try ContractFixtures.body("categories_response.json"), as: UTF8.self)
        return transport
    }

    private func appCategory(_ identifier: String) -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: identifier,
            actions: [UNNotificationAction(identifier: "\(identifier)-action", title: "App action", options: [])],
            intentIdentifiers: [],
            options: []
        )
    }

    private func registered(_ center: SpyCategoryCenter) -> [String: UNNotificationCategory] {
        Dictionary(uniqueKeysWithValues: (center.registeredCategories ?? []).map { ($0.identifier, $0) })
    }

    // MARK: - The backend shape

    func testTheFixtureRegistersEveryCategoryWithItsButtons() async throws {
        let center = SpyCategoryCenter()
        let store = SpyCategoryStore()
        await CategoryRegistrar(transport: try fixtureTransport(), center: center, store: store).registerCategories()

        let byId = registered(center)
        XCTAssertEqual(Set(byId.keys), ["offer_actions", "order_update"])

        let offer = try XCTUnwrap(byId["offer_actions"]).actions
        XCTAssertEqual(offer.map(\.identifier), ["view", "dismiss", "reply"])
        XCTAssertEqual(offer.map(\.title), ["View offer", "Not now", "Reply"])
        XCTAssertEqual(offer[0].options, [.foreground])
        XCTAssertEqual(offer[1].options, [.destructive])
        XCTAssertTrue(offer[2] is UNTextInputNotificationAction, "the reply action takes typed text")

        let order = try XCTUnwrap(byId["order_update"]).actions
        XCTAssertEqual(order.map(\.identifier), ["track"])
        XCTAssertEqual(order[0].title, "Track order")
        XCTAssertEqual(order[0].options, [.foreground])

        XCTAssertEqual(store.cachedCategories?.map(\.identifier), ["offer_actions", "order_update"])
    }

    // MARK: - Merge with the app's categories

    func testTheAppsOwnCategoriesSurvive() async throws {
        let center = SpyCategoryCenter()
        let own = appCategory("app_own")
        center.existingCategories = [own]
        await CategoryRegistrar(transport: try fixtureTransport(), center: center, store: SpyCategoryStore())
            .registerCategories()

        let byId = registered(center)
        XCTAssertEqual(Set(byId.keys), ["app_own", "offer_actions", "order_update"])
        XCTAssertTrue(byId["app_own"] === own, "the app's category must be passed through untouched")
        XCTAssertEqual(byId["app_own"]?.actions.map(\.identifier), ["app_own-action"])
    }

    func testADashboardCategoryReplacesAnAppCategoryWithTheSameIdentifier() async throws {
        let center = SpyCategoryCenter()
        center.existingCategories = [appCategory("offer_actions")]
        await CategoryRegistrar(transport: try fixtureTransport(), center: center, store: SpyCategoryStore())
            .registerCategories()

        XCTAssertEqual(registered(center)["offer_actions"]?.actions.map(\.identifier), ["view", "dismiss", "reply"])
        XCTAssertEqual(center.registeredCategories?.count, 2)
    }

    func testACategoryTheDashboardNoLongerSendsLeavesButTheAppsStay() async throws {
        let store = SpyCategoryStore()
        store.stubbedCache = [CategoryDTO(identifier: "retired", actions: [])]
        let center = SpyCategoryCenter()
        let own = appCategory("app_own")
        center.existingCategories = [own, UNNotificationCategory(identifier: "retired", actions: [],
                                                                  intentIdentifiers: [], options: [])]
        await CategoryRegistrar(transport: try fixtureTransport(), center: center, store: store).registerCategories()

        XCTAssertEqual(Set(registered(center).keys), ["app_own", "offer_actions", "order_update"])
    }

    func testReRegisteringFromTheCacheKeepsTheAppsCategories() async throws {
        let store = SpyCategoryStore()
        store.stubbedCache = [CategoryDTO(identifier: "cached", actions: [
            ActionDTO(identifier: "go", buttonTitle: "Go", opensAppToForeground: true)
        ])]
        let center = SpyCategoryCenter()
        center.existingCategories = [appCategory("app_own")]
        await CategoryRegistrar(transport: StubCategoryTransport(), center: center, store: store)
            .reRegisterCachedCategories()

        XCTAssertEqual(Set(registered(center).keys), ["app_own", "cached"])
    }

    func testAFailedFetchLeavesTheCenterAlone() async throws {
        let transport = StubCategoryTransport()
        transport.shouldFail = true
        let center = SpyCategoryCenter()
        center.existingCategories = [appCategory("app_own")]
        await CategoryRegistrar(transport: transport, center: center, store: SpyCategoryStore(), onError: { _ in })
            .registerCategories()
        XCTAssertNil(center.registeredCategories)
    }

    // MARK: - Text input title comes from the definition

    func testTheTextInputButtonTakesItsTitleFromTheDefinition() async throws {
        let transport = StubCategoryTransport()
        transport.responseJSON = """
        [{"identifier": "chat", "actions": [
          {"identifier": "reply", "buttonTitle": "Responder", "input": true},
          {"identifier": "quick", "buttonTitle": "Rapido", "input": true,
           "inputButtonTitle": "Enviar", "inputPlaceholder": "Mensagem"}
        ]}]
        """
        let center = SpyCategoryCenter()
        await CategoryRegistrar(transport: transport, center: center, store: SpyCategoryStore()).registerCategories()

        let actions = try XCTUnwrap(registered(center)["chat"]).actions
        let reply = try XCTUnwrap(actions[0] as? UNTextInputNotificationAction)
        XCTAssertEqual(reply.title, "Responder")
        XCTAssertEqual(reply.textInputButtonTitle, "Responder")
        XCTAssertEqual(reply.textInputPlaceholder, "")
        let quick = try XCTUnwrap(actions[1] as? UNTextInputNotificationAction)
        XCTAssertEqual(quick.textInputButtonTitle, "Enviar")
        XCTAssertEqual(quick.textInputPlaceholder, "Mensagem")
    }
}
