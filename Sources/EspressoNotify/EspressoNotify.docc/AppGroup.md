# The App Group

One shared container for the app and its Notification Service Extension.

## Overview

The extension runs in its own process. The App Group is how it reaches what the app knows. Create the group in the Apple Developer
account (an id such as `group.com.example.myapp`), enable **App Groups** on both targets with the same id, and pass the id to the
SDK:

```swift
EspressoConfig(projectId: "pk_YOUR_PROJECT_KEY", appGroupId: "group.com.example.myapp")
```

### What goes through the group

- In the group's Keychain access group: the push token, the device id, the signing key and the key that seals the queue files.
- In the group's container: the extension's queue file (`espresso_nse_queue.json`) and the app's own queue.
- In the group's `UserDefaults`, non-secret flags only: the project key, the API address, the pins, and whether consent is required
  and given and whether the SDK is disabled.

### Without a group

The extension still shows the notification, but it cannot read the token, so it reports nothing and cannot sign. Entitlements and Info.plist templates are in `sdk-ios/Samples`.
