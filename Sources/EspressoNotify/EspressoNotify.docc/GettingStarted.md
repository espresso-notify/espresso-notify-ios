# Getting started

Add the package, start the SDK, forward the token and ask for permission.

## Overview

You need the project's **public** key (`pk_...`) from the dashboard, the Push Notifications capability on your app target, and your
project's APNs credentials configured in the dashboard. A secret key (`sk_...`) is refused by ``EspressoNotify/initialize(_:)``.

The package has two products. Link `EspressoNotify` to the app and `EspressoNotifyServiceExtension` to the Notification Service
Extension. Add the package by its URL, `https://github.com/espresso-notify/espresso-notify-ios`, from version 0.1.0.

### Start the SDK and forward the token

A SwiftUI app receives the APNs token only through a `UIApplicationDelegate`:

```swift
@main
struct MyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    var body: some Scene { WindowGroup { ContentView() } }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        do {
            try EspressoNotify.initialize(EspressoConfig(
                projectId: "pk_YOUR_PROJECT_KEY",
                appGroupId: "group.com.example.myapp"))
        } catch {
            print("EspressoNotify.initialize failed: \(error.localizedDescription)")
        }
        EspressoNotify.setupNotificationDelegate()
        EspressoNotify.handleColdStart(launchOptions)
        return true
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { await EspressoNotify.handleDidRegister(deviceToken: deviceToken) }
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        EspressoNotify.handleDidFailToRegister(error)
    }
}
```

``EspressoNotify/initialize(_:)`` throws a typed error for an invalid key and never crashes the app. Install the notification
delegate with ``EspressoNotify/setupNotificationDelegate()`` before `didFinishLaunching` returns: a tap that launched the app can
arrive at once, and iOS shows no banner in the foreground without it.

### Ask for permission

```swift
let status = try await EspressoNotify.requestPermission()
```

``EspressoNotify/requestPermission(options:)`` shows the system prompt when the status is undetermined and always asks iOS for the
token, so a launch with permission already granted still delivers it. The SDK registers the device when the token arrives, retries
failures that can pass, keeps the token across launches and replaces it when it rotates.

### Next

- <doc:ServiceExtension> for images and the `received` report.
- <doc:Identity> to link the device to your user.
- The sample app in the package (`Sources/EspressoNotifySampleApp`) is this flow, complete.
