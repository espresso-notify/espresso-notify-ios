// Espresso Notify sample app - the entry point.
//
// The sample is a Swift package target: it compiles for the iOS Simulator and is read as the
// reference for the wiring an app needs. To run it on a device, create an Xcode app target, add
// these files and the templates in sdk-ios/Samples (Info.plist, entitlements, service extension).
// Add the SDK with Swift Package Manager: https://github.com/espresso-notify/espresso-notify-ios
//
// What the wiring is, in the order it happens:
//   1. SampleAppDelegate.application(_:didFinishLaunchingWithOptions:) starts the SDK, installs
//      its notification delegate and registers the tap handler, before launch returns.
//   2. The system calls the delegate with the APNs token; the delegate forwards it to the SDK.
//   3. ContentView asks for permission, shows what arrives and what is tapped.

import SwiftUI

@main
struct SampleApp: App {

    #if canImport(UIKit)
    // The adaptor is how a SwiftUI app receives the UIApplicationDelegate callbacks that carry the
    // APNs token and the remote notifications.
    @UIApplicationDelegateAdaptor(SampleAppDelegate.self) private var appDelegate
    #endif

    var body: some Scene {
        WindowGroup {
            ContentView(model: SampleModel.shared)
        }
    }
}
