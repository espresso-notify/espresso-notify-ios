# Taps and deep links

Know what the user tapped, and open the link of the push only when you allow it.

## Overview

The SDK's notification delegate (``EspressoNotify/setupNotificationDelegate()``) reports a tap on the notification as `opened`, a tap on
a button as `clicked`, and a dismissal as `dismissed`, once each. To react in your app:

```swift
_ = try? EspressoNotify.onNotificationOpened { event in
    // event.notificationId, event.payload, event.url, event.actionId, event.replyText
}
```

``EspressoNotifyOpenedEvent/actionId`` is `nil` for a tap on the notification itself; ``EspressoNotifyOpenedEvent/replyText`` carries
the text typed into a text-input action. A tap that arrives before the handler exists (the one that launched the app) is kept, up to
five, and given to the first handler registered, so register it early.

### Opening links

With `handleDeepLinks` on, the SDK opens the `url` of a tap on the notification body (not of a button), after your handlers ran:

```swift
EspressoConfig(projectId: "pk_YOUR_PROJECT_KEY",
               handleDeepLinks: true,
               deepLinkAllowList: ["myapp://", "https://shop.example.com"])
```

An entry is a scheme (`myapp://`, every link of that scheme) or a scheme and host (`https://shop.example.com`). The list is empty by
default, so nothing opens. A link is never opened when its scheme is `javascript`, `data`, `file`, `vbscript`, `blob`, `about`,
`intent` or `content`, however the list reads, nor when it has a space, no scheme, or credentials.

### Foreground

A push that arrives while the app is open is shown with `foregroundPresentationOptions` (default banner, list, badge and sound; pass
`[]` to show nothing).

### Silent pushes

Forward `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` to ``EspressoNotify/handleRemoteNotification(userInfo:)``. It
returns `true` for a push of Espresso Notify and never reports `received`: Apple throttles silent pushes and the extension does not
run for them.
