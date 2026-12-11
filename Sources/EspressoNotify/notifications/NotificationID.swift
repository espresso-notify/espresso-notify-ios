// The one reader of the notification id in a push payload.
//
// The backend sends `notificationId` as a STRING ("8123", fixtures apns_*.json), while an app,
// a test or an older payload may carry a number. The delegate adapter, the Notification Service
// Extension and the silent-push handler all read the id through this type, so a string id can
// never again be silently dropped by one of them (the React Native SDK does the same in
// `_idOfData`).

import Foundation

/// Reads the notification id from a payload. `package` visibility: the service extension target
/// calls it too.
package enum NotificationID {

    /// The id of `userInfo`: `notificationId`, else `notification_id` (React Native order).
    /// `nil` when neither key holds a usable id.
    package static func parse(from userInfo: [AnyHashable: Any]) -> UInt? {
        for key in ["notificationId", "notification_id"] as [AnyHashable] {
            if let id = parse(userInfo[key]) { return id }
        }
        return nil
    }

    /// The id of a tap on an Espresso Notify push: only the key `notificationId`
    /// that the server writes into every push, and only the form the server writes: a string of 1 to 15 digits with no
    /// leading zero (what a push carries), or a whole number from 1 to 2^53 - 1. A local notification, a push of another
    /// sender and anything else give `nil`: the SDK does not treat it as a tap on a message of Espresso Notify. The
    /// React Native SDK applies the same rule.
    package static func espressoTap(from userInfo: [AnyHashable: Any]) -> UInt? {
        switch userInfo["notificationId"] {
        case let text as String:
            let bytes = Array(text.utf8)
            guard !bytes.isEmpty, bytes.count <= 15, bytes[0] != 0x30,
                  bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            return UInt(text)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            if CFNumberIsFloatType(number) { return nil }
            let value = number.int64Value
            guard value >= 1, value <= 9_007_199_254_740_991, number.compare(NSNumber(value: value)) == .orderedSame else { return nil }
            return UInt(value)
        default:
            return nil
        }
    }

    /// One value as an id. A number must be a whole number of zero or more; a string must be
    /// ASCII digits only (no sign, no space, no fraction). Booleans, empty strings and values
    /// above `UInt.max` give `nil`. `userInfo` is server-controlled, so nothing here traps.
    package static func parse(_ value: Any?) -> UInt? {
        switch value {
        case let text as String:
            guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            return UInt(text)
        case let number as NSNumber:
            // A boolean is an NSNumber too: `true` is not the id 1.
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            if CFNumberIsFloatType(number) {
                let d = number.doubleValue
                guard d.isFinite, d >= 0, d == d.rounded(), d < 18_446_744_073_709_551_616 else { return nil }
                return UInt(d)
            }
            guard number.compare(NSNumber(value: 0)) != .orderedAscending else { return nil }
            return number.uintValue
        default:
            return nil
        }
    }
}
