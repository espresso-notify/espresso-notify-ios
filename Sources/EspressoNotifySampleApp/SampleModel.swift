// Espresso Notify sample app - what the screen shows about taps and the test notification.

import Foundation
import SwiftUI
import EspressoNotify

/// The state of the screen. Main-actor: SwiftUI reads it, the tap handler writes it.
@MainActor
final class SampleModel: ObservableObject {

    static let shared = SampleModel()

    /// The last tap, described for the screen.
    @Published private(set) var lastTap: String?
    /// How many taps arrived since launch.
    @Published private(set) var tapCount = 0

    /// Called for every tap, with the values the SDK hands to `onNotificationOpened`.
    func record(_ event: EspressoNotifyOpenedEvent) {
        tapCount += 1
        lastTap = SampleModel.describe(event)
    }

    /// A tap in words: which notification, which button, what was typed, which link.
    nonisolated static func describe(_ event: EspressoNotifyOpenedEvent) -> String {
        var parts = ["notification \(event.notificationId.map(String.init) ?? "without an id")"]
        parts.append(event.actionId.map { "button \($0)" } ?? "body")
        if let reply = event.replyText { parts.append("reply \"\(reply)\"") }
        if let url = event.url { parts.append("link \(url)") }
        return parts.joined(separator: ", ")
    }
}
