# Templates for a new Xcode app

The sample app in `Sources/EspressoNotifySampleApp` is a Swift package target: `swift build` checks
that it compiles for the iOS Simulator, but an app that receives pushes is an Xcode app target. To
run the sample on a device, create an iOS app and a Notification Service Extension in Xcode, add the
sample's `.swift` files to the app, and start from these templates. Every identifier is an example:
replace the bundle ids, the App Group and the URL scheme with yours.

| File | Goes to | What it carries |
| --- | --- | --- |
| `App.Info.plist.template` | the app's Info.plist | `remote-notification` background mode, the URL scheme of the deep link |
| `App.entitlements.template` | the app's `.entitlements` | push (`aps-environment`), the App Group, App Attest |
| `NotificationService.Info.plist.template` | the extension's Info.plist | the extension point, its principal class, `EspressoAppGroupId` |
| `NotificationService.entitlements.template` | the extension's `.entitlements` | the same App Group as the app |
| `NotificationService.swift.template` | the extension's source | the subclass of `EspressoNotificationServiceBase` |

`aps-environment` and the App Attest environment are `development` while you build from Xcode; the
distribution profile changes them to `production` on its own.

Add the package with Swift Package Manager: https://github.com/espresso-notify/espresso-notify-ios (from 0.1.0).
