// What a tap sends.
//
// A tap on the body of a notification is one `opened` and no `clicked`; a tap on an action button is one
// `clicked` that carries the button's `action_id` and no `opened`. The delegate adapter and the real
// EventTracker run end to end over a recording transport, and the outgoing track bodies are counted. The
// expected `clicked` body is the generated fixture track_clicked_action.json.
//
//   - body tap: one `opened`, no `clicked`, no `action_id`
//   - button tap: one `clicked` whose `action_id` is the button id (the fixture's), no `opened`
//   - a button id the server would refuse is left out and the click is still counted
//   - a queued `clicked` keeps its `action_id` in the batch body too
//
// feature: tracking.tap-semantics

import XCTest
import UserNotifications
@testable import EspressoNotify

final class TapSemanticsTests: XCTestCase {

    private var fixture: [String: Any] = [:]

    override func setUpWithError() throws {
        try super.setUpWithError()
        fixture = try ContractFixtures.object("track_clicked_action.json")
    }

    private var notificationId: Int { fixture["notification_id"] as! Int }
    private var buttonId: String { fixture["action_id"] as! String }
    private let track = "/v1/notifications/track"

    private func makeRig() async throws -> (transport: ScriptedTransport, delegate: EspressoNotificationDelegate) {
        let transport = ScriptedTransport()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_tap_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = EspressoStore(transport: transport, container: dir)
        await store.setLastToken(fixture["push_token"] as! String)
        return (transport, EspressoNotificationDelegate(eventSink: EventTracker(store: store)))
    }

    private func tap(_ rig: (transport: ScriptedTransport, delegate: EspressoNotificationDelegate), _ action: String,
                     request: String, id: Int? = nil) {
        rig.delegate.handleNotificationResponse(
            requestId: request, actionIdentifier: action, userInfo: ["notificationId": id ?? notificationId], completionHandler: {})
    }

    /// The bodies sent to the track route once `count` of them left (polls, never a flat sleep).
    private func sentBodies(_ transport: ScriptedTransport, count: Int) async throws -> [[String: Any]] {
        let deadline = Date().addingTimeInterval(3)
        while transport.calls(to: track).count < count && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        // Give a wrong extra event the time to show up before the count is judged.
        try await Task.sleep(nanoseconds: 150_000_000)
        return try transport.calls(to: track).map { try transport.body(of: $0) }
    }

    func testTS1_aBodyTapSendsOneOpenedAndNoClicked() async throws {
        let rig = try await makeRig()

        tap(rig, UNNotificationDefaultActionIdentifier, request: "req-body")

        // Nothing reported `received` for this id, so the implicit one goes first.
        let bodies = try await sentBodies(rig.transport, count: 2)
        XCTAssertEqual(bodies.compactMap { $0["event"] as? String }, ["received", "opened"],
                       "an implicit received, one opened and nothing else")
        XCTAssertEqual(bodies[0]["implicit"] as? Bool, true)
        XCTAssertNil(bodies[1]["action_id"], "a body tap has no action_id")
        XCTAssertEqual(bodies[1]["notification_id"] as? Int, notificationId)
    }

    func testTS2_aButtonTapSendsOneClickedWithItsActionIdAndNoOpened() async throws {
        let rig = try await makeRig()

        tap(rig, buttonId, request: "req-button")

        let bodies = try await sentBodies(rig.transport, count: 1)
        XCTAssertEqual(bodies.compactMap { $0["event"] as? String }, ["clicked"], "one clicked and no opened")
        let sent = bodies[0]
        XCTAssertEqual(sent["action_id"] as? String, fixture["action_id"] as? String, "the id of the button")
        XCTAssertEqual(sent["notification_id"] as? Int, fixture["notification_id"] as? Int)
        XCTAssertEqual(sent["push_token"] as? String, fixture["push_token"] as? String)
        XCTAssertTrue(Set(sent.keys).isSubset(of: Set(fixture.keys)), "no key the generated fixture does not have")
    }

    func testTS3_aButtonIdTheServerWouldRefuseIsLeftOutAndTheClickIsStillCounted() async throws {
        let rig = try await makeRig()
        let refused = ["", String(repeating: "a", count: 65), "reply\nnow", "re\u{200B}ply"]
        // One notification each: the queue counts a byte-identical body once.
        for (index, id) in refused.enumerated() { tap(rig, id, request: "req-\(index)", id: notificationId + index) }

        let bodies = try await sentBodies(rig.transport, count: refused.count)
        XCTAssertEqual(bodies.compactMap { $0["event"] as? String }, Array(repeating: "clicked", count: refused.count))
        XCTAssertTrue(bodies.allSatisfy { $0["action_id"] == nil }, "no refused id travels")
        XCTAssertTrue(EventValidation.isValidActionId(String(repeating: "a", count: 64)), "64 characters are taken")
        XCTAssertTrue(EventValidation.isValidActionId("responder-ação"), "letters of any script are taken")
    }

    func testTS4_aQueuedClickedKeepsItsActionIdInTheBatchBody() throws {
        let token = fixture["push_token"] as! String
        let single = try JSONSerialization.data(withJSONObject: [
            "action_id": buttonId, "event": "clicked", "notification_id": notificationId, "push_token": token])
        let member = try XCTUnwrap(TrackBatch.member(endpoint: track, body: single))
        XCTAssertEqual(member.actionId, buttonId)

        let body = try XCTUnwrap(TrackBatch.body(for: [member]))
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let events = try XCTUnwrap(sent["events"] as? [[String: Any]])
        XCTAssertEqual(events.first?["action_id"] as? String, buttonId)
        XCTAssertEqual(events.first?["event"] as? String, "clicked")

        let opened = try JSONSerialization.data(withJSONObject: [
            "action_id": buttonId, "event": "opened", "notification_id": notificationId, "push_token": token])
        XCTAssertNil(TrackBatch.member(endpoint: track, body: opened), "only a clicked carries an action_id; the rest goes alone")
    }
}
