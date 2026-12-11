# Using Firebase

Send through FCM on iOS with the separate `EspressoNotifyFCM` package.

## Overview

The core package has no Firebase dependency. Apps that already use Firebase Cloud Messaging add the package
`EspressoNotifyFCM`, which depends on this one. With Firebase the APNs token belongs to Firebase, which exchanges it for an FCM
registration token; the token the backend needs is the FCM one.

- Create the configuration with ``EspressoConfig`` `provider` set to ``EspressoProvider/fcm``. The APNs token you forward to
  ``EspressoNotify/handleDidRegister(deviceToken:)`` is then ignored (the backend refuses an APNs token registered as `fcm`).
- The bridge hands the Firebase token to ``EspressoNotify/handlePushToken(_:provider:)`` with ``EspressoProvider/fcm``. It is
  registered verbatim, and a rotation releases the old token, registers the new one and identifies the user again.
- With `FirebaseAppDelegateProxyEnabled` set to `NO` in Info.plist, give Firebase the APNs token yourself:

```swift
func application(_ application: UIApplication,
                 didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    Messaging.messaging().apnsToken = deviceToken
}
```

Do not enable Firebase's delegate proxy together with ``EspressoNotify/swizzle()``: both would try to own the delegate.
`EspressoNotifyFCM` is a separate package and is not published yet.
