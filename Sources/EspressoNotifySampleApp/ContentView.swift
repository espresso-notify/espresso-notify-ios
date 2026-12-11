// Espresso Notify sample app - the screen.
//
// Shows the steps of a push flow and what the SDK reports back:
//   - ask for permission (the APNs token then reaches the delegate, SampleAppDelegate);
//   - schedule a local test notification with an image, two buttons and a deep link;
//   - the last tap and the number of taps, from onNotificationOpened;
//   - the queue (events waiting, events given up on) and a flush button.

import SwiftUI
import UserNotifications
import EspressoNotify

struct ContentView: View {

    @ObservedObject var model: SampleModel

    private let testDelay: TimeInterval = 5

    @State private var status: String?
    @State private var permission = "unknown"
    @State private var queue = "-"

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("Espresso Notify").font(.largeTitle).bold()
                Text("Sample app, SDK \(EspressoNotify.version)")
                    .font(.subheadline).foregroundStyle(.secondary)

                Divider()

                Button("Ask for notification permission") { Task { await askForPermission() } }
                    .buttonStyle(.borderedProminent)
                Text("Permission: \(permission)").font(.footnote)

                Button("Send a test notification (\(Int(testDelay))s)") { Task { await sendTest() } }
                    .buttonStyle(.bordered)
                Text("Put the app in the background, then tap the notification or one of its buttons.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)

                Divider()

                Text("Last tap: \(model.lastTap ?? "none yet")").font(.footnote)
                Text("Taps since launch: \(model.tapCount)").font(.footnote)

                Divider()

                Button("Send a custom event") { EspressoNotify.trackEvent("sample.button_tapped") }
                    .buttonStyle(.bordered)
                Button("Flush the queue") { Task { await flush() } }
                    .buttonStyle(.bordered)
                Text("Queue: \(queue)").font(.footnote)

                if let status {
                    Text(status).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            .padding()
        }
        .task { await refresh() }
    }

    private func askForPermission() async {
        do {
            let result = try await EspressoNotify.requestPermission()
            permission = result.rawValue
        } catch {
            status = "Permission request failed: \(error.localizedDescription)"
        }
    }

    private func sendTest() async {
        // Reports the outcome on screen instead of throwing: a sample that dies on a denied
        // permission teaches the wrong lesson about how the SDK behaves.
        do {
            try await TestNotification.schedule(after: testDelay)
            status = "Scheduled. It arrives in \(Int(testDelay))s."
        } catch {
            status = "Could not schedule: \(error.localizedDescription)"
        }
    }

    private func flush() async {
        await EspressoNotify.flush()
        await refresh()
    }

    private func refresh() async {
        if let current = try? await EspressoNotify.getPermissionStatus() { permission = current.rawValue }
        let stats = await EspressoNotify.queueStats()
        queue = "\(stats.pending) waiting, \(stats.dropped) given up on"
    }
}
