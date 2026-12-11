# Espresso Notify for iOS

The Swift package that registers an iPhone or iPad with [Espresso Notify](https://docs.espressonotify.com/docs/sdks/ios),
shows the pushes you send from the dashboard (image, buttons, deep link), and reports what happens to them: received, opened,
clicked, dismissed, converted.

## Requirements

- iOS 15 or later, Xcode 16 or later (Swift tools 6.0).
- An Espresso Notify project with its APNs credentials configured in the dashboard, and the project's **public** key (`pk_...`).
  Never put a secret key (`sk_...`) in an app: the SDK refuses it.
- The Push Notifications capability on the app, and an App Group shared with a Notification Service Extension if you want
  images and the `received` report (see [Service extension](#service-extension)).

## Install

The package has two products: `EspressoNotify` (the SDK, no Firebase) and `EspressoNotifyServiceExtension` (the base class of the
extension). In Xcode, **File > Add Package Dependencies...** and paste the repository URL, or in a `Package.swift`:

```swift
.package(url: "https://github.com/espresso-notify/espresso-notify-ios", .upToNextMajor(from: "0.1.0"))
```

Link `EspressoNotify` to the app target and `EspressoNotifyServiceExtension` to the extension target. Firebase support is a separate package (see [Firebase](#firebase)). CocoaPods is supported only from the git repository
(`pod 'EspressoNotify', :git => ...`); the trunk is not used.

## Quick start

A SwiftUI app receives the APNs token only through an app delegate:

```swift
import SwiftUI
import EspressoNotify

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
            print("EspressoNotify.initialize failed: \(error.localizedDescription)")   // never crashes the app
        }
        // Before launch returns: a tap that launched the app can arrive at once.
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

Then ask for permission when it makes sense for your users:

```swift
let status = try await EspressoNotify.requestPermission()   // .granted, .denied or .undetermined
```

The SDK registers the device when the token arrives, retries a failure that can pass, keeps the token across launches and
replaces it when it rotates. The sample app in `Sources/EspressoNotifySampleApp` is this flow, complete, and `Samples/` has the
Info.plist and entitlement templates.

## Service extension

Without a Notification Service Extension a push shows no image and iOS reports no `received` to the SDK. Add the target in Xcode,
link `EspressoNotifyServiceExtension`, and subclass:

```swift
import EspressoNotifyServiceExtension

final class NotificationService: EspressoNotificationServiceBase {}
```

The extension needs the **same App Group** as the app, and its Info.plist needs `EspressoAppGroupId` with the group id. The
extension shows the image (`image`, then `fcm_options.image`, then `media_url`; at most 4 MB and 10 seconds), keeps the thread, and
reports `received` through the group. If the report fails it waits in a queue file in the group and the app sends it at its next
start or foreground. Pass the same id as `EspressoConfig.appGroupId`. Templates: `Samples/NotificationService.*.template`.

## App Group

One group id is shared by the app, the extension and `EspressoConfig.appGroupId`. It carries the push token, the device id and the
signing key (in the shared Keychain access group), the extension's queue file, and a few non-secret flags in the group's
`UserDefaults` (project key, API address, pins, consent and opt-out state). If the group is missing the extension still shows the
notification, but it cannot report `received` or sign its request.

## Identity

```swift
try await EspressoNotify.devices.identify(
    externalId: "user-1001",
    user: EspressoNotifyUserTraits(name: "Ana Example"),
    identityToken: tokenFromYourServer,      // when the project verifies identities
    metadata: ["plan": "pro"])               // user metadata, JSON values, at most 4096 bytes
try await EspressoNotify.devices.unregister(token: token)   // logout: the device stays, the user is cleared
try await EspressoNotify.forgetDevice(identityToken: tokenFromYourServer)   // erase: the device and its data
```

`identityToken` is a signed token (a JWT, ES256) that **your server** mints with the private key of the project and the external
id as its subject; the SDK only forwards it, as `identity_token`, on `register` with a user, `identify`, the erasure and the
preferences calls. A token expires, so you also give the SDK a provider, once, in the configuration:

```swift
let config = EspressoConfig(
    projectId: "pk_...",
    identityTokenProvider: { externalId in
        try await myServer.identityToken(for: externalId)   // returns the signed token
    })
```

When a call is answered `401` with the code `identity_token_expired`, the SDK calls the provider **once** with the external id,
keeps the new token and sends the call again **once**. Calls of one user that expire together share one provider call. With no
provider, a provider that throws or returns an empty string, a second failure, or any other error, the error of the call reaches
your code and nothing is tried again. A token rotation identifies the user again with the stored token and renews it the same way.
The token is kept in the Keychain with the user, never in the offline queue and never in a log; a logout removes it. After an app
restart that left no identified user, `forgetDevice(identityToken:externalId:)`, `getPreferences(externalId:identityToken:)` and
`setPreferences(_:externalId:identityToken:)` take the `externalId` to ask the provider for.

**Breaking:** `identityHash` is gone. `EspressoNotifyUserTraits(identityHash:)`, `identify(identityHash:)`
and `forgetDevice` take `identityToken:` instead, and the SDK never sends `identity_hash` again. The first launch
of this version deletes the Keychain item an earlier build kept the old value under. A logout clears the user and the token and
keeps the device id and the signing key. `forgetDevice` deletes the device on the server and leaves nothing on the phone; a 404
(already gone) still clears the phone.

## Consent and opt-out

With `EspressoConfig(requireConsent: true)` the SDK sends nothing and stores nothing but the consent flag until
`await EspressoNotify.setConsentGiven(true)`; the token that arrived meanwhile is registered at that moment, and the extension reports
no `received`. `await EspressoNotify.disableSDK()` stops everything until `enableSDK()` and survives a relaunch.
`EspressoNotify.wipeLocalData()` clears the user data on the phone at once and erases the device on the server in one request; when the server does not confirm, the device keeps its id and the SDK logs one warning (remove it with your secret key or in the dashboard).

## Events

`autoTrack` (on by default) reports `app_opened` and permission changes. Taps, buttons and dismissals are reported by the SDK's
notification delegate. You add your own:

```swift
EspressoNotify.trackEvent("order.completed")        // business event, 1-64 characters: letters, digits, _ . : -
EspressoNotify.trackConversion("8123")              // the notification id, as a string; no amount
await EspressoNotify.flush()                        // send the queue now
let stats = await EspressoNotify.queueStats()       // pending and dropped
```

Events are batched, sent after a random wait of up to 30 seconds for `received` and `dismissed`, kept in an encrypted queue file, and
dropped when the server refuses them for good, after three days, or (`app_opened`) after 30 minutes. Revenue is reported from your
server to `POST /v1/conversions`, not from the app.

## Taps and deep links

```swift
_ = try? EspressoNotify.onNotificationOpened { event in
    // event.notificationId, event.payload, event.url, event.actionId (nil for the body), event.replyText
}
```

With `EspressoConfig(handleDeepLinks: true, deepLinkAllowList: ["myapp://", "https://shop.example.com"])` the SDK opens the `url` of a
tap on the notification itself, only when its scheme (or scheme and host) is in the list, and never `javascript:`, `data:`,
`file:` and similar. `foregroundPresentationOptions` chooses how a push is shown while the app is open.

## Firebase

This package sends through APNs and never pulls Firebase. Support for apps that receive iOS pushes through Firebase Cloud Messaging
comes in a separate package, `EspressoNotifyFCM`, which is not published yet.

## Attestation

`try await EspressoNotify.attest()` proves with Apple App Attest that the app is genuine and on a real device; the server then
accepts the device's identity writes on a project that requires attestation. It needs `EspressoConfig(signingEnabled: true)`, a
registered device, and the entitlement `com.apple.developer.devicecheck.appattest-environment` on the app (`development` from Xcode,
`production` from the distribution profile). On a simulator or a device without App Attest it throws
`EspressoNotifyError.attestationUnavailable("app_attest_unsupported")` and sends nothing. Device attestation is an ENTERPRISE feature:
on another plan the call reports `attestationUnavailable("feature_not_available")`.

To attest once after each registration without calling it yourself, set `EspressoConfig(attestAfterRegister: true)` (off by default; it needs
`signingEnabled`). It runs after `register` returned, only while consent is given and the SDK is on, and a failure never throws: it logs
one warning with the text `attestation_failed` and the next registration tries again. A project in Enforce mode needs it on.

## Pinning

Certificate pinning is **opt-in and no pin ships with the SDK**: the certificate authority of the API host can change without
notice, and a wrong built-in pin would cut every installed app off. To pin, give the SPKI SHA-256 hashes (base64) of
certificates in the chain you trust (the leaf, an intermediate or the root; the connection is accepted when any one of them
matches, so pin an intermediate and keep a backup pin):

```swift
EspressoConfig(projectId: "pk_YOUR_PROJECT_KEY", pins: ["<base64 spki hash>", "<backup>"], requirePinning: true)
```

With `requirePinning` a request fails with `EspressoNotifyError.pinningNotActive` while no pin is set. A release build refuses a
plain `http` API address.

## Privacy

The package ships privacy manifests (`PrivacyInfo.xcprivacy`) for the SDK and the extension. The SDK uses `UserDefaults` only
(reasons `CA92.1` and `1C8F.1`), never the advertising identifier and no tracking. It collects the device id (the IDFV) and push
token, the user id and name your app gives it, notification and app-open events, and language, time zone and app and OS versions.
It also collects the brand and the model of the device (`device_brand` and `device_model`, from the hardware identifier of the
system), so the dashboard can tell which phone each user has. The name the person gave the device is never read, stored or sent.

## Documentation

- DocC articles in `Sources/EspressoNotify/EspressoNotify.docc` (build with
  `xcodebuild docbuild -scheme EspressoNotify -destination 'generic/platform=iOS Simulator'`).
- The docs site: https://docs.espressonotify.com/docs/sdks/ios
- `RELEASE.md` is the release procedure; `CHANGELOG.md` the list of changes.

## License

Apache License 2.0, see `LICENSE` and `NOTICE`.
