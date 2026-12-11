# The Notification Service Extension

Show the image of a push and report that it was received.

## Overview

Without a Notification Service Extension a push shows no image, and iOS runs none of your code for a push that arrives while the
app is closed, so the SDK cannot report `received`. The extension is a small target that the system starts for every visible push
that asks for it (the backend sets `mutable-content` when the push has an image).

### Add it

1. In Xcode, **File > New > Target > Notification Service Extension**.
2. Link the `EspressoNotifyServiceExtension` product to the target.
3. Replace the generated class:

```swift
import EspressoNotifyServiceExtension

final class NotificationService: EspressoNotificationServiceBase {}
```

4. Give the extension the same App Group as the app (<doc:AppGroup>), and add `EspressoAppGroupId` with the group id to the
   extension's Info.plist: the extension has no access to your `EspressoConfig`.

### What it does

- Downloads the image from `image` (what the backend writes), then `fcm_options.image`, then `media_url`, only over `http` or
  `https`, at most 4 MB and 10 seconds; if the download fails the notification is shown without it.
- Keeps the thread of the notification (`aps.thread-id`) so pushes group.
- Reports `received`: the event is written to a queue file in the App Group first, sent from the extension (signed with the
  app's key when the app uses request signing), and removed from the file when the server answers. If it fails, the app sends
  it at its next start or foreground.
- Reports nothing while the app requires consent and the user has not given it, or after ``EspressoNotify/disableSDK()``.
- Always delivers the notification, even on an error or when the system is about to stop it.

Override `didReceive(_:withContentHandler:)` to change the content and call `super` first.
